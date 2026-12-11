package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"testing"
)

func chatRecord(kind, id string, base int64, payload string) chatChange {
	var obj map[string]any
	if err := json.Unmarshal([]byte(payload), &obj); err != nil {
		panic(err)
	}
	if kind == "conversation" {
		obj["createdAt"], obj["updatedAt"] = "2026-10-13T00:00:00Z", "2026-10-13T00:00:00Z"
		obj["messageIds"], obj["selectedRevisions"] = []string{}, map[string]string{}
	} else {
		obj["timestamp"] = "2026-10-13T00:00:00Z"
	}
	b, _ := json.Marshal(obj)
	return chatChange{record: record{Kind: kind, ID: id, Payload: b}, BaseSeq: base}
}

func TestServerChatCommitIsAtomicVersionedAndIdempotent(t *testing.T) {
	s, h := testService(t)
	a, b := pair(t, s, h, "a"), pair(t, s, h, "b")
	conversation := chatRecord("conversation", "c", 0, `{"id":"c","title":"first"}`)
	message := chatRecord("message", "m", 0, `{"id":"m","conversationId":"c","role":"user","isStreaming":false,"parts":[]}`)
	commit := chatCommit{ChangeID: "first", Records: []chatChange{conversation, message}}
	status, body := request(t, h, "POST", "/v1/chat/commit", a, commit)
	if status != 200 {
		t.Fatalf("commit: %d %s", status, body)
	}
	var result struct {
		Records []record `json:"records"`
	}
	if json.Unmarshal(body, &result) != nil || len(result.Records) != 2 {
		t.Fatal(string(body))
	}
	if result.Records[0].Updated <= 0 || result.Records[0].Origin != "a" || result.Records[0].Seq != 1 {
		t.Fatal("server must allocate the version and timestamp")
	}
	status, replay := request(t, h, "POST", "/v1/chat/commit", a, commit)
	if status != 200 || !bytes.Equal(body, replay) {
		t.Fatal("retry must replay its receipt")
	}
	commit.Records[0] = chatRecord("conversation", "c", 0, `{"id":"c","title":"different"}`)
	status, _ = request(t, h, "POST", "/v1/chat/commit", a, commit)
	if status != 409 {
		t.Fatal("reused operation ID must reject a different body")
	}
	stale := chatCommit{ChangeID: "stale", Records: []chatChange{
		chatRecord("conversation", "new", 0, `{"id":"new","title":"must roll back"}`), conversation,
	}}
	status, _ = request(t, h, "POST", "/v1/chat/commit", b, stale)
	if status != 409 {
		t.Fatal("stale writer must reject")
	}
	var count int
	if err := s.db.QueryRow("SELECT COUNT(*) FROM records WHERE id='new'").Scan(&count); err != nil || count != 0 {
		t.Fatal("batch conflict must roll back all changes")
	}
	status, _ = request(t, h, "POST", "/v1/changes", a, pushRequest{ChangeID: "legacy", DeviceID: "a", Records: []record{{Kind: "conversation", ID: "legacy", Updated: now(), Payload: json.RawMessage(`{}`)}}})
	if status != 409 {
		t.Fatal("legacy merging must be disabled")
	}
	conversation.BaseSeq = result.Records[0].Seq
	conversation = chatRecord("conversation", "c", result.Records[0].Seq, `{"id":"c","title":"second"}`)
	status, _ = request(t, h, "POST", "/v1/chat/commit", b, chatCommit{ChangeID: "second", Records: []chatChange{conversation}})
	if status != 200 {
		t.Fatal("current revision must be writable from another device")
	}
}

func TestServerChatImportNeverOverwritesAndParentCannotChange(t *testing.T) {
	s, h := testService(t)
	token := pair(t, s, h, "a")
	records := []chatChange{
		chatRecord("conversation", "c", 0, `{"id":"c","title":"canonical"}`),
		chatRecord("conversation", "other", 0, `{"id":"other","title":"other"}`),
		chatRecord("message", "m", 0, `{"id":"m","conversationId":"c","role":"user","isStreaming":true,"parts":[]}`),
	}
	status, body := request(t, h, "POST", "/v1/chat/commit", token, chatCommit{ChangeID: "initial", Records: records})
	if status != 200 {
		t.Fatal(string(body))
	}
	records[0] = chatRecord("conversation", "c", 0, `{"id":"c","title":"stale local copy"}`)
	status, body = request(t, h, "POST", "/v1/chat/commit", token, chatCommit{ChangeID: "import", Import: true, Records: records[:1]})
	if status != 200 || bytes.Contains(body, []byte("stale local copy")) {
		t.Fatal("import must return the existing canonical row")
	}
	records[2] = chatRecord("message", "m", 3, `{"id":"m","conversationId":"other","role":"user","isStreaming":false,"parts":[]}`)
	status, _ = request(t, h, "POST", "/v1/chat/commit", token, chatCommit{ChangeID: "reparent", Records: records[2:]})
	if status != 400 {
		t.Fatal("message identity must retain its conversation")
	}
	records[0].BaseSeq, records[0].Deleted = 1, true
	status, _ = request(t, h, "POST", "/v1/chat/commit", token, chatCommit{ChangeID: "delete", Records: records[:1]})
	if status != 200 {
		t.Fatal("delete failed")
	}
	var deleted bool
	if err := s.db.QueryRow("SELECT deleted FROM records WHERE kind='message' AND id='m'").Scan(&deleted); err != nil || !deleted {
		t.Fatal("conversation deletion must cascade on the server")
	}
	status, _ = request(t, h, "POST", "/v1/chat/commit", token, chatCommit{ChangeID: "late", Records: []chatChange{chatRecord("message", "late", 0, `{"id":"late","conversationId":"c","role":"user","isStreaming":false,"parts":[]}`)}})
	if status != 409 {
		t.Fatal("deleted parent must refuse late messages")
	}
}

func TestImportRestoresLegacyAttachmentsWithoutOverwritingText(t *testing.T) {
	s, h := testService(t)
	token := pair(t, s, h, "a")
	old := chatRecord("message", "m", 0, `{"id":"m","conversationId":"c","role":"user","isStreaming":false,"parts":[{"kind":"text","payload":"server edited text"},{"kind":"text","payload":"[Attachment: available on the source device]"}]}`)
	push(t, h, token, "a", "legacy", record{Kind: "conversation", ID: "c", Updated: now(), Payload: chatRecord("conversation", "c", 0, `{"id":"c","title":"legacy"}`).Payload}, record{Kind: "message", ID: "m", Updated: now(), Payload: old.Payload})
	data := []byte("old attachment")
	id := fmt.Sprintf("%x", sha256.Sum256(data))
	req, _ := http.NewRequest("PUT", h.URL+"/v1/assets/"+id, bytes.NewReader(data))
	req.Header.Set("Authorization", "Bearer "+token)
	res, err := h.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != 200 {
		t.Fatal("upload failed")
	}
	attachment, _ := json.Marshal(map[string]string{"uri": "kelivo-asset:" + id, "name": "old.txt"})
	var local map[string]any
	json.Unmarshal(old.Payload, &local)
	local["parts"] = []any{map[string]string{"kind": "text", "payload": "stale device text"}, map[string]string{"kind": "file", "payload": string(attachment)}}
	old.Payload, _ = json.Marshal(local)
	status, body := request(t, h, "POST", "/v1/chat/commit", token, chatCommit{ChangeID: "import-attachment", Import: true, Records: []chatChange{old}})
	if status != 200 || !bytes.Contains(body, []byte("server edited text")) || bytes.Contains(body, []byte("stale device text")) || !bytes.Contains(body, []byte(id)) {
		t.Fatalf("unsafe attachment import: %d %s", status, body)
	}
}

func TestServerChatAssetsAreAuthenticatedAndHashVerified(t *testing.T) {
	s, h := testService(t)
	token := pair(t, s, h, "a")
	data := []byte("attachment bytes")
	id := fmt.Sprintf("%x", sha256.Sum256(data))
	put := func(token string, data []byte) int {
		req, _ := http.NewRequest("PUT", h.URL+"/v1/assets/"+id, bytes.NewReader(data))
		req.Header.Set("Authorization", "Bearer "+token)
		res, err := h.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		io.Copy(io.Discard, res.Body)
		return res.StatusCode
	}
	if put("", data) != 401 || put(token, []byte("wrong")) != 400 || put(token, data) != 200 {
		t.Fatal("upload boundary failed")
	}
	status, body := request(t, h, "GET", "/v1/assets/"+id, token, nil)
	if status != 200 || !bytes.Equal(body, data) {
		t.Fatal("attachment did not round trip")
	}
	status, _ = request(t, h, "GET", "/v1/assets/"+id, "", nil)
	if status != 401 {
		t.Fatal("download requires device authentication")
	}
}
