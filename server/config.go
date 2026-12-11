package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
)

type configuration struct {
	Revision int64                      `json:"revision"`
	Settings map[string]json.RawMessage `json:"settings"`
}

func (s *service) configuration(w http.ResponseWriter, r *http.Request, _ string) {
	if r.Method == http.MethodGet {
		var raw string
		err := s.db.QueryRowContext(r.Context(), "SELECT value FROM meta WHERE key='configuration_v1'").Scan(&raw)
		if errors.Is(err, sql.ErrNoRows) {
			jsonResponse(w, 200, configuration{})
			return
		}
		if err != nil {
			apiError(w, 500, "server_error")
			return
		}
		var result configuration
		if json.Unmarshal([]byte(raw), &result) != nil {
			apiError(w, 500, "server_error")
			return
		}
		jsonResponse(w, 200, result)
		return
	}
	var input struct {
		BaseRevision int64                      `json:"baseRevision"`
		Settings     map[string]json.RawMessage `json:"settings"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 2*1024*1024))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&input) != nil || input.BaseRevision < 0 || input.Settings == nil || len(input.Settings) > 1000 {
		apiError(w, 400, "invalid_sync_config")
		return
	}
	if decoder.Decode(new(any)) != io.EOF {
		apiError(w, 400, "invalid_sync_config")
		return
	}
	for key := range input.Settings {
		if !strings.HasSuffix(key, "_v1") {
			apiError(w, 400, "invalid_sync_config")
			return
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.BeginTx(r.Context(), nil)
	if err != nil {
		apiError(w, 500, "server_error")
		return
	}
	defer tx.Rollback()
	var raw string
	current := configuration{}
	err = tx.QueryRowContext(r.Context(), "SELECT value FROM meta WHERE key='configuration_v1'").Scan(&raw)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		apiError(w, 500, "server_error")
		return
	}
	if err == nil && json.Unmarshal([]byte(raw), &current) != nil {
		apiError(w, 500, "server_error")
		return
	}
	if input.BaseRevision != current.Revision {
		apiError(w, 409, "config_conflict")
		return
	}
	current = configuration{Revision: current.Revision + 1, Settings: input.Settings}
	encoded, err := json.Marshal(current)
	if err == nil {
		_, err = tx.ExecContext(r.Context(), "INSERT INTO meta(key,value) VALUES('configuration_v1',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", string(encoded))
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		apiError(w, 500, "server_error")
		return
	}
	jsonResponse(w, 200, map[string]any{"revision": current.Revision})
}
