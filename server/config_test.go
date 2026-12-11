package main

import (
	"encoding/json"
	"testing"
)

func TestConfigurationIndependentOfChatHistory(t *testing.T) {
	s, h := testService(t)
	token := pair(t, s, h, "config-device")
	if status, _ := request(t, h, "GET", "/v1/config", "", nil); status != 401 {
		t.Fatalf("unauthenticated config: %d", status)
	}
	status, raw := request(t, h, "GET", "/v1/config", token, nil)
	if status != 200 {
		t.Fatalf("read empty config: %d %s", status, raw)
	}
	status, raw = request(t, h, "PUT", "/v1/config", token, map[string]any{"baseRevision": 0, "settings": map[string]any{"theme_mode_v1": "dark"}})
	if status != 200 {
		t.Fatalf("write config: %d %s", status, raw)
	}
	var saved struct {
		Revision int `json:"revision"`
	}
	if err := json.Unmarshal(raw, &saved); err != nil || saved.Revision != 1 {
		t.Fatalf("bad revision: %s", raw)
	}
	if status, _ = request(t, h, "PUT", "/v1/config", token, map[string]any{"baseRevision": 0, "settings": map[string]any{"theme_mode_v1": "light"}}); status != 409 {
		t.Fatalf("stale update: %d", status)
	}
	status, raw = request(t, h, "GET", "/v1/config", token, nil)
	var result struct {
		Revision int            `json:"revision"`
		Settings map[string]any `json:"settings"`
	}
	if err := json.Unmarshal(raw, &result); status != 200 || err != nil || result.Settings["theme_mode_v1"] != "dark" {
		t.Fatalf("overwritten config: %d %s", status, raw)
	}
	var count int
	if err := s.db.QueryRow("SELECT COUNT(*) FROM changes").Scan(&count); err != nil || count != 0 {
		t.Fatalf("config changed chat cursor: %d %v", count, err)
	}
	if status, _ = request(t, h, "PUT", "/v1/config", token, map[string]any{"baseRevision": 1, "settings": map[string]any{"messages": []any{}}}); status != 400 {
		t.Fatalf("chat payload accepted: %d", status)
	}
}
