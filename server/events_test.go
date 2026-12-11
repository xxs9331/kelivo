package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

func TestEventsPublishCommittedCursorReconnectAndRevoke(t *testing.T) {
	s, h := testService(t)
	a := pair(t, s, h, "sender")
	b := pair(t, s, h, "receiver")
	if status, _ := request(t, h, "GET", "/v1/events", "", nil); status != 401 {
		t.Fatal(status)
	}
	connect := func() (*http.Response, *bufio.Reader) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		t.Cleanup(cancel)
		req, _ := http.NewRequestWithContext(ctx, "GET", h.URL+"/v1/events", nil)
		req.Header.Set("Authorization", "Bearer "+b)
		res, err := h.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { res.Body.Close() })
		if res.StatusCode != 200 || res.Header.Get("Content-Type") != "text/event-stream" || res.Header.Get("X-Accel-Buffering") != "no" {
			t.Fatal("event headers")
		}
		return res, bufio.NewReader(res.Body)
	}
	read := func(reader *bufio.Reader, expected int64) {
		var frame strings.Builder
		for {
			line, err := reader.ReadString('\n')
			if err != nil {
				t.Fatal(err)
			}
			frame.WriteString(line)
			if line == "\n" {
				break
			}
		}
		if frame.String() != fmt.Sprintf("event: changes\ndata: %d\n\n", expected) {
			t.Fatal("unexpected notification", frame.String())
		}
	}
	res, reader := connect()
	read(reader, 0)
	pushed := push(t, h, a, "sender", "first", conversation("c", now(), "private body stays outside notifications"))
	read(reader, pushed.Cursor)
	res.Body.Close()
	pushed = push(t, h, a, "sender", "second", conversation("c", now()+1, "offline change"))
	_, reader = connect()
	read(reader, pushed.Cursor)
	if status, _ := request(t, h, "DELETE", "/v1/devices/receiver", a, nil); status != 204 {
		t.Fatal(status)
	}
	if _, err := reader.ReadByte(); err != io.EOF {
		t.Fatal("revoked event connection must close", err)
	}
}

func TestEventsBoundOpenConnections(t *testing.T) {
	s, h := testService(t)
	token := pair(t, s, h, "a")
	for range cap(s.eventSlots) {
		s.eventSlots <- struct{}{}
	}
	if status, _ := request(t, h, "GET", "/v1/events", token, nil); status != 429 {
		t.Fatal(status)
	}
}
