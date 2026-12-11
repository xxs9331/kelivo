package main

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type chatChange struct {
	record
	BaseSeq int64 `json:"baseSeq"`
}

type chatCommit struct {
	ChangeID string       `json:"changeId"`
	Records  []chatChange `json:"records"`
	Import   bool         `json:"import"`
}

func (s *service) activateChat(w http.ResponseWriter, r *http.Request, _ string) {
	tx, err := s.db.BeginTx(r.Context(), nil)
	if err != nil {
		apiError(w, 500, "server_error")
		return
	}
	defer tx.Rollback()
	stamp := now()
	_, err = tx.Exec(`INSERT INTO changes(kind,id,updated_at,deleted,origin_device,payload)
SELECT kind,id,?,deleted,origin_device,json_set(payload,'$.messageOrder',
 ROW_NUMBER() OVER (PARTITION BY json_extract(payload,'$.conversationId') ORDER BY json_extract(payload,'$.timestamp'),id)-1)
FROM records WHERE kind='message' AND deleted=0 AND json_type(payload,'$.messageOrder') IS NULL`, stamp)
	if err == nil {
		_, err = tx.Exec(`UPDATE records SET
 payload=(SELECT payload FROM changes WHERE kind=records.kind AND id=records.id ORDER BY server_seq DESC LIMIT 1),
 server_seq=(SELECT MAX(server_seq) FROM changes WHERE kind=records.kind AND id=records.id),updated_at=?
 WHERE kind='message' AND deleted=0 AND json_type(payload,'$.messageOrder') IS NULL`, stamp)
	}
	if err == nil {
		_, err = tx.Exec("INSERT OR REPLACE INTO meta VALUES ('chat_mode','server')")
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		apiError(w, 500, "server_error")
		return
	}
	s.notify()
	jsonResponse(w, 200, map[string]string{"mode": "server"})
}

func (s *service) commitChat(w http.ResponseWriter, r *http.Request, device string) {
	var req chatCommit
	if !decode(w, r, &req, 16<<20) {
		return
	}
	if !validID(req.ChangeID) || len(req.Records) == 0 || len(req.Records) > 10000 {
		apiError(w, 400, "invalid_request")
		return
	}
	seen := map[string]bool{}
	objects := map[string]map[string]any{}
	for _, change := range req.Records {
		key := change.Kind + ":" + change.ID
		if !validID(change.ID) || (change.Kind != "conversation" && change.Kind != "message") || change.BaseSeq < 0 || seen[key] || len(change.Payload) > 1<<20 || (req.Import && change.BaseSeq != 0) {
			apiError(w, 400, "invalid_record")
			return
		}
		seen[key] = true
		if change.Deleted {
			continue
		}
		var obj map[string]any
		if json.Unmarshal(change.Payload, &obj) != nil || obj["id"] != change.ID {
			apiError(w, 400, "invalid_record")
			return
		}
		if !validChatPayload(change.Kind, obj) {
			apiError(w, 400, "invalid_chat_payload")
			return
		}
		if change.Kind == "conversation" {
			if _, ok := obj["title"].(string); !ok {
				apiError(w, 400, "invalid_conversation")
				return
			}
		} else {
			role, ok := obj["role"].(string)
			if !ok || (role != "user" && role != "assistant" && role != "system" && role != "tool") {
				apiError(w, 400, "invalid_message")
				return
			}
			parent, ok := obj["conversationId"].(string)
			if !ok || !validID(parent) {
				apiError(w, 400, "invalid_message")
				return
			}
			if _, ok := obj["isStreaming"].(bool); !ok {
				apiError(w, 400, "invalid_message")
				return
			}
			parts, ok := obj["parts"].([]any)
			if !ok {
				apiError(w, 400, "invalid_message")
				return
			}
			for _, item := range parts {
				part, ok := item.(map[string]any)
				if !ok {
					apiError(w, 400, "invalid_message")
					return
				}
				kind, validKind := part["kind"].(string)
				payload, validPayload := part["payload"].(string)
				if !validKind || !validPayload {
					apiError(w, 400, "invalid_message")
					return
				}
				if kind == "image" || kind == "file" {
					var attachment map[string]any
					if json.Unmarshal([]byte(payload), &attachment) != nil {
						apiError(w, 400, "invalid_attachment")
						return
					}
					uri, ok := attachment["uri"].(string)
					if !ok || !strings.HasPrefix(uri, "kelivo-asset:") || !validAssetHash(strings.TrimPrefix(uri, "kelivo-asset:")) {
						apiError(w, 400, "attachment_requires_upload")
						return
					}
					if _, err := os.Stat(filepath.Join(s.assetDirectory, strings.TrimPrefix(uri, "kelivo-asset:"))); err != nil {
						apiError(w, 400, "attachment_missing")
						return
					}
				}
			}
		}
		objects[key] = obj
	}
	b, _ := json.Marshal(req)
	requestHash := hash(string(b))
	tx, err := s.db.BeginTx(r.Context(), nil)
	if err != nil {
		apiError(w, 500, "server_error")
		return
	}
	defer tx.Rollback()
	var oldHash, oldResponse string
	err = tx.QueryRow("SELECT request_hash,response FROM push_receipts WHERE device_id=? AND change_id=?", device, "chat:"+req.ChangeID).Scan(&oldHash, &oldResponse)
	if err == nil {
		if oldHash != requestHash {
			apiError(w, 409, "change_id_reused")
			return
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_, _ = io.WriteString(w, oldResponse)
		return
	}
	if err != sql.ErrNoRows {
		apiError(w, 500, "server_error")
		return
	}
	previous := map[string]record{}
	for _, change := range req.Records {
		old, err := scanRecord(tx.QueryRow("SELECT "+columns+" FROM records WHERE kind=? AND id=?", change.Kind, change.ID))
		if err != nil && err != sql.ErrNoRows {
			apiError(w, 500, "server_error")
			return
		}
		if !req.Import && (old.Seq != change.BaseSeq || (old.Deleted && !change.Deleted)) {
			apiError(w, 409, "chat_version_conflict")
			return
		}
		previous[change.Kind+":"+change.ID] = old
	}
	for _, change := range req.Records {
		if change.Kind != "message" || change.Deleted || (req.Import && previous["message:"+change.ID].Seq != 0) {
			continue
		}
		obj := objects["message:"+change.ID]
		parent := obj["conversationId"].(string)
		var parentDeleted bool
		parentExists := false
		for _, candidate := range req.Records {
			if candidate.Kind == "conversation" && candidate.ID == parent {
				parentExists, parentDeleted = true, candidate.Deleted
				if req.Import && previous["conversation:"+parent].Seq != 0 {
					parentDeleted = previous["conversation:"+parent].Deleted
				}
			}
		}
		if !parentExists {
			err := tx.QueryRow("SELECT deleted FROM records WHERE kind='conversation' AND id=?", parent).Scan(&parentDeleted)
			parentExists = err == nil
		}
		if !parentExists || parentDeleted {
			apiError(w, 409, "chat_parent_missing")
			return
		}
		old := previous["message:"+change.ID]
		if old.Seq != 0 && !old.Deleted {
			var oldObject map[string]any
			if json.Unmarshal(old.Payload, &oldObject) != nil || oldObject["conversationId"] != parent {
				apiError(w, 400, "chat_message_parent_changed")
				return
			}
		}
	}
	out := []record{}
	stamp := now()
	for _, change := range req.Records {
		old := previous[change.Kind+":"+change.ID]
		if req.Import && old.Seq != 0 {
			// The old text-only protocol kept attachment bytes on the source device.
			if obj, ok := importChatAttachments(old, objects[change.Kind+":"+change.ID]); ok {
				objects[change.Kind+":"+change.ID] = obj
			} else {
				out = append(out, old)
				continue
			}
		}
		incoming := change.record
		incoming.Updated, incoming.Origin = stamp, device
		var payload any
		if incoming.Deleted {
			incoming.Payload = nil
		} else {
			obj := objects[incoming.Kind+":"+incoming.ID]
			if incoming.Kind == "conversation" {
				obj["updatedAt"] = time.UnixMicro(stamp).UTC().Format(time.RFC3339Nano)
			}
			if incoming.Kind == "message" {
				if value, ok := obj["messageOrder"].(float64); ok {
					if value < 0 || value != float64(int64(value)) || value > 1<<53 {
						apiError(w, 400, "invalid_message_order")
						return
					}
				} else {
					var order int64
					if err := tx.QueryRow("SELECT COALESCE(MAX(CAST(json_extract(payload,'$.messageOrder') AS INTEGER)),-1)+1 FROM records WHERE kind='message' AND deleted=0 AND json_extract(payload,'$.conversationId')=?", obj["conversationId"]).Scan(&order); err != nil {
						apiError(w, 500, "server_error")
						return
					}
					obj["messageOrder"] = order
				}
			}
			incoming.Payload, err = json.Marshal(obj)
			if err != nil {
				apiError(w, 400, "invalid_record")
				return
			}
			payload = string(incoming.Payload)
		}
		result, err := tx.Exec("INSERT INTO changes(kind,id,updated_at,deleted,origin_device,payload) VALUES (?,?,?,?,?,?)", incoming.Kind, incoming.ID, stamp, incoming.Deleted, device, payload)
		if err != nil {
			apiError(w, 500, "server_error")
			return
		}
		incoming.Seq, err = result.LastInsertId()
		if err == nil {
			_, err = tx.Exec("INSERT INTO records(kind,id,updated_at,deleted,origin_device,payload,server_seq) VALUES (?,?,?,?,?,?,?) ON CONFLICT(kind,id) DO UPDATE SET updated_at=excluded.updated_at,deleted=excluded.deleted,origin_device=excluded.origin_device,payload=excluded.payload,server_seq=excluded.server_seq", incoming.Kind, incoming.ID, stamp, incoming.Deleted, device, payload, incoming.Seq)
		}
		if err != nil {
			apiError(w, 500, "server_error")
			return
		}
		out = append(out, incoming)
	}
	for _, change := range req.Records {
		if change.Kind != "conversation" || !change.Deleted || req.Import {
			continue
		}
		rows, err := tx.Query("SELECT id FROM records WHERE kind='message' AND deleted=0 AND json_extract(payload,'$.conversationId')=?", change.ID)
		if err != nil {
			apiError(w, 500, "server_error")
			return
		}
		var children []string
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				apiError(w, 500, "server_error")
				return
			}
			children = append(children, id)
		}
		err = rows.Err()
		rows.Close()
		if err != nil {
			apiError(w, 500, "server_error")
			return
		}
		for _, id := range children {
			result, err := tx.Exec("INSERT INTO changes(kind,id,updated_at,deleted,origin_device,payload) VALUES ('message',?,?,1,?,NULL)", id, stamp, device)
			if err != nil {
				apiError(w, 500, "server_error")
				return
			}
			seq, err := result.LastInsertId()
			if err == nil {
				_, err = tx.Exec("UPDATE records SET updated_at=?,deleted=1,origin_device=?,payload=NULL,server_seq=? WHERE kind='message' AND id=?", stamp, device, seq, id)
			}
			if err != nil {
				apiError(w, 500, "server_error")
				return
			}
		}
	}
	body, err := json.Marshal(map[string]any{"records": out})
	if err == nil {
		_, err = tx.Exec("INSERT INTO push_receipts VALUES (?,?,?,?)", device, "chat:"+req.ChangeID, requestHash, string(body))
	}
	if err == nil {
		_, err = tx.Exec("INSERT OR REPLACE INTO meta VALUES ('chat_mode','server')")
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		apiError(w, 500, "server_error")
		return
	}
	s.notify()
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(body)
}

func validChatPayload(kind string, obj map[string]any) bool {
	date := func(value any) bool {
		text, ok := value.(string)
		if !ok {
			return false
		}
		if _, err := time.Parse(time.RFC3339Nano, text); err == nil {
			return true
		}
		_, err := time.Parse("2006-01-02T15:04:05.999999999", text)
		return err == nil
	}
	stringMap := func(value any) bool {
		values, ok := value.(map[string]any)
		if !ok {
			return false
		}
		for _, v := range values {
			if _, ok := v.(string); !ok {
				return false
			}
		}
		return true
	}
	if kind == "conversation" {
		if !date(obj["createdAt"]) || !date(obj["updatedAt"]) || !stringMap(obj["selectedRevisions"]) {
			return false
		}
		ids, ok := obj["messageIds"].([]any)
		if !ok {
			return false
		}
		for _, id := range ids {
			if _, ok := id.(string); !ok {
				return false
			}
		}
	} else {
		if !date(obj["timestamp"]) {
			return false
		}
		if value := obj["providerArtifacts"]; value != nil && !stringMap(value) {
			return false
		}
		if value := obj["prompt"]; value != nil {
			prompt, ok := value.(map[string]any)
			if !ok {
				return false
			}
			if _, ok := prompt["payload"].(string); !ok {
				return false
			}
			if _, ok := prompt["carriesMemorySnapshot"].(bool); !ok {
				return false
			}
		}
	}
	for _, key := range []string{"groupId", "assistantId", "modelId", "providerId", "chatModelProvider", "chatModelId", "summary", "translation", "reasoningText", "reasoningSegmentsJson", "senderId"} {
		if value := obj[key]; value != nil {
			if _, ok := value.(string); !ok {
				return false
			}
		}
	}
	for _, key := range []string{"version", "truncateIndex", "messageOrder", "totalTokens", "promptTokens", "completionTokens", "cachedTokens", "durationMs", "firstTokenMs", "reasoningTokens", "cacheWriteTokens", "lastMemoryExtractedOrder", "lastSummarizedMessageCount"} {
		if value := obj[key]; value != nil {
			n, ok := value.(float64)
			if !ok || math.Trunc(n) != n || math.Abs(n) > 1<<53 {
				return false
			}
		}
	}
	return true
}

func importChatAttachments(old record, local map[string]any) (map[string]any, bool) {
	if old.Kind != "message" || old.Deleted || local == nil {
		return nil, false
	}
	var canonical map[string]any
	if json.Unmarshal(old.Payload, &canonical) != nil || canonical["conversationId"] != local["conversationId"] {
		return nil, false
	}
	parts, ok := canonical["parts"].([]any)
	if !ok {
		return nil, false
	}
	var kept, attachments []any
	placeholder := false
	for _, raw := range parts {
		part, ok := raw.(map[string]any)
		if ok && part["kind"] == "text" && part["payload"] == "[Attachment: available on the source device]" {
			placeholder = true
		} else {
			kept = append(kept, raw)
		}
	}
	if !placeholder {
		return nil, false
	}
	for _, raw := range local["parts"].([]any) {
		part := raw.(map[string]any)
		if part["kind"] == "image" || part["kind"] == "file" {
			attachments = append(attachments, raw)
		}
	}
	if len(attachments) == 0 {
		return nil, false
	}
	canonical["parts"] = append(kept, attachments...)
	return canonical, true
}

func validAssetHash(value string) bool {
	decoded, err := hex.DecodeString(value)
	return err == nil && len(decoded) == sha256.Size && value == strings.ToLower(value)
}

func (s *service) putAsset(w http.ResponseWriter, r *http.Request, _ string) {
	id := r.PathValue("hash")
	if !validAssetHash(id) {
		apiError(w, 400, "invalid_asset")
		return
	}
	if err := os.MkdirAll(s.assetDirectory, 0700); err != nil {
		apiError(w, 500, "server_error")
		return
	}
	f, err := os.CreateTemp(s.assetDirectory, ".upload-")
	if err != nil {
		apiError(w, 500, "server_error")
		return
	}
	defer os.Remove(f.Name())
	defer f.Close()
	h := sha256.New()
	if _, err = io.Copy(io.MultiWriter(f, h), http.MaxBytesReader(w, r.Body, 32<<20)); err != nil {
		apiError(w, 413, "asset_too_large")
		return
	}
	if fmt.Sprintf("%x", h.Sum(nil)) != id {
		apiError(w, 400, "asset_hash_mismatch")
		return
	}
	if err = f.Sync(); err == nil {
		err = f.Close()
	}
	if err == nil {
		err = os.Rename(f.Name(), filepath.Join(s.assetDirectory, id))
	}
	if err == nil {
		directory, openErr := os.Open(s.assetDirectory)
		if openErr != nil {
			err = openErr
		} else {
			err = directory.Sync()
			directory.Close()
		}
	}
	if err != nil {
		apiError(w, 500, "server_error")
		return
	}
	jsonResponse(w, 200, map[string]string{"hash": id})
}

func (s *service) getAsset(w http.ResponseWriter, r *http.Request, _ string) {
	id := r.PathValue("hash")
	if !validAssetHash(id) {
		apiError(w, 400, "invalid_asset")
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	http.ServeFile(w, r, filepath.Join(s.assetDirectory, id))
}
