package run

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func (h *fakeHost) converseMessages(text string) {
	messages := []any{map[string]any{"role": "user", "content": []any{
		map[string]any{"type": "text", "text": "<system-reminder>\nnotes\n</system-reminder>"},
		map[string]any{"type": "text", "text": text},
	}}}
	for {
		blocks, stop, err := h.callMessages(messages)
		if err != nil {
			h.fail(err.Error())
			return
		}
		if stop == "end_turn" {
			return
		}
		var results []any
		for _, b := range blocks {
			if b["type"] == "tool_use" {
				results = append(results, map[string]any{"type": "tool_result", "tool_use_id": b["id"],
					"content": []any{map[string]any{"type": "text", "text": "Bash succeeded. Exit code: 0.\nok"}}})
			}
		}
		if stop != "tool_use" || len(results) != 1 {
			h.fail(fmt.Sprintf("stop %q with %d tool calls", stop, len(results)))
			return
		}
		results = append(results, map[string]any{"type": "text", "text": "<system-reminder>keep going</system-reminder>"})
		messages = append(messages, map[string]any{"role": "assistant", "content": blocks},
			map[string]any{"role": "user", "content": results})
		time.Sleep(testSleep)
	}
}

func (h *fakeHost) callMessages(messages []any) (blocks []map[string]any, stop string, err error) {
	body, err := json.Marshal(map[string]any{"model": "claude-test", "stream": true, "tools": []any{map[string]any{"name": "bash"}}, "messages": messages})
	if err != nil {
		return nil, "", err
	}
	resp, err := h.client.Post(h.url+"?beta=true", "application/json", bytes.NewReader(body))
	if err != nil {
		return nil, "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, "", fmt.Errorf("model call status %d", resp.StatusCode)
	}
	var args strings.Builder
	sc := bufio.NewScanner(resp.Body)
	for sc.Scan() {
		data, ok := strings.CutPrefix(sc.Text(), "data: ")
		if !ok {
			continue
		}
		var ev struct {
			Type  string         `json:"type"`
			Block map[string]any `json:"content_block"`
			Delta struct {
				Text       string `json:"text"`
				Partial    string `json:"partial_json"`
				StopReason string `json:"stop_reason"`
			} `json:"delta"`
		}
		if err := json.Unmarshal([]byte(data), &ev); err != nil {
			return nil, "", err
		}
		switch ev.Type {
		case "content_block_start":
			args.Reset()
			blocks = append(blocks, ev.Block)
		case "content_block_delta":
			b := blocks[len(blocks)-1]
			if b["type"] == "text" {
				b["text"] = b["text"].(string) + ev.Delta.Text
			}
			args.WriteString(ev.Delta.Partial)
		case "content_block_stop":
			if b := blocks[len(blocks)-1]; b["type"] == "tool_use" {
				b["input"] = json.RawMessage(args.String())
			}
		case "message_delta":
			stop = ev.Delta.StopReason
		}
	}
	return blocks, stop, sc.Err()
}

func TestRunAnthropicWire(t *testing.T) {
	dir := t.TempDir()
	planDir := writePlan(t, dir, 2, 2, testSleep)
	prof := writeProfile(t, dir, map[string]any{"wire": "anthropic-messages", "route": "/v1/messages"})
	out := filepath.Join(dir, "out")
	s := startSession(t, "--plan", planDir, "--harness", prof, "--out", out, "--cpus", "2")
	handshake(t, s, dir, "", 2)
	s.expect("drained")
	s.send(map[string]any{"type": "seal"})
	if fin := s.expect("finished"); fin["calls"] != float64(8) {
		t.Fatalf("finished = %v", fin)
	}
	if code := s.end(); code != 0 {
		t.Fatalf("exit %d; stderr: %s", code, s.stderr.String())
	}
	for _, c := range readRows[callOut](t, filepath.Join(out, "calls.ndjson")) {
		if c.DoneOutcome != "none" || c.DoneDueNs != 0 || c.SentNs < c.DueNs || (c.Kind != nil) != (c.ArgsNs != nil) {
			t.Errorf("row %+v", c)
		}
	}
}
