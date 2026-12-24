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

func (h *fakeHost) converseChat(text string) {
	messages := []any{map[string]any{"role": "system", "content": "notes"},
		map[string]any{"role": "user", "content": text}}
	for {
		content, calls, stop, err := h.callChat(messages)
		if err != nil {
			h.fail(err.Error())
			return
		}
		if stop == "stop" {
			return
		}
		if stop != "tool_calls" || len(calls) != 1 {
			h.fail(fmt.Sprintf("stop %q with %d tool calls", stop, len(calls)))
			return
		}
		messages = append(messages,
			map[string]any{"role": "assistant", "content": content, "tool_calls": calls},
			map[string]any{"role": "tool", "tool_call_id": calls[0]["id"], "content": "Bash succeeded. Exit code: 0.\nok"})
		time.Sleep(testSleep)
	}
}

func (h *fakeHost) callChat(messages []any) (content string, calls []map[string]any, stop string, err error) {
	body, err := json.Marshal(map[string]any{"model": "local-test", "stream": true,
		"stream_options": map[string]any{"include_usage": true},
		"tools":          []any{map[string]any{"type": "function"}}, "messages": messages})
	if err != nil {
		return "", nil, "", err
	}
	resp, err := h.client.Post(h.url, "application/json", bytes.NewReader(body))
	if err != nil {
		return "", nil, "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", nil, "", fmt.Errorf("model call status %d", resp.StatusCode)
	}
	sc := bufio.NewScanner(resp.Body)
	for sc.Scan() {
		data, ok := strings.CutPrefix(sc.Text(), "data: ")
		if !ok {
			continue
		}
		if data == "[DONE]" {
			return content, calls, stop, nil
		}
		var ev struct {
			Choices []struct {
				Delta struct {
					Content string `json:"content"`
					Calls   []struct {
						ID       string `json:"id"`
						Function struct {
							Name      string `json:"name"`
							Arguments string `json:"arguments"`
						} `json:"function"`
					} `json:"tool_calls"`
				} `json:"delta"`
				FinishReason string `json:"finish_reason"`
			} `json:"choices"`
		}
		if err := json.Unmarshal([]byte(data), &ev); err != nil {
			return "", nil, "", err
		}
		for _, c := range ev.Choices {
			content += c.Delta.Content
			stop += c.FinishReason
			for _, d := range c.Delta.Calls {
				if d.ID != "" {
					calls = append(calls, map[string]any{"id": d.ID, "type": "function",
						"function": map[string]any{"name": d.Function.Name, "arguments": ""}})
				}
				f := calls[len(calls)-1]["function"].(map[string]any)
				f["arguments"] = f["arguments"].(string) + d.Function.Arguments
			}
		}
	}
	return "", nil, "", fmt.Errorf("stream ended without [DONE]: %v", sc.Err())
}

func TestRunChatWire(t *testing.T) {
	dir := t.TempDir()
	planDir := writePlan(t, dir, 2, 2, testSleep)
	prof := writeProfile(t, dir, map[string]any{"wire": "openai-chat", "route": "/chat/completions"})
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
