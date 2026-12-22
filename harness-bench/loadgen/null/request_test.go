package null

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
)

type decodedRequest struct {
	Model  string        `json:"model"`
	Stream bool          `json:"stream"`
	Input  []decodedItem `json:"input"`
}

type decodedItem struct {
	Type    string      `json:"type"`
	Role    string      `json:"role"`
	Content []inputText `json:"content"`
	CallID  string      `json:"call_id"`
	Name    string      `json:"name"`
	Args    string      `json:"arguments"`
	Output  string      `json:"output"`
}

func itemKeys(items []decodedItem) []string {
	var keys []string
	for _, item := range items {
		key := item.Type
		if key == "" {
			key = item.Role
		}
		if item.CallID != "" {
			key += " " + item.CallID
		}
		keys = append(keys, key)
	}
	return keys
}

func userTurn(text string) message {
	return message{Role: "user", Content: []inputText{{Type: "input_text", Text: text}}}
}

func resultItem(callID string) functionOutputItem {
	return functionOutputItem{Type: "function_call_output", CallID: callID, Output: bashOutput}
}

func buildRequest(preamble string, items []any, skipResult bool) ([]byte, error) {
	var tr transcript
	developer := message{Role: "developer", Content: []inputText{{Type: "input_text", Text: preamble}}}
	for _, item := range append([]any{developer}, items...) {
		if err := tr.add(item); err != nil {
			return nil, err
		}
	}
	return tr.request(skipResult)
}

func TestBuildRequest(t *testing.T) {
	const preamble = "preamble"
	call1 := json.RawMessage(bashCall)
	call2 := json.RawMessage(`{"type":"function_call","name":"Bash","call_id":"r2-call","arguments":"{\"cmd\":\"false\"}"}`)
	tests := []struct {
		name       string
		transcript []any
		skipResult bool
		want       []string
	}{
		{name: "first request", transcript: []any{userTurn("agent 0")}, want: []string{"developer", "user"}},
		{
			name:       "one earlier call",
			transcript: []any{userTurn("agent 0"), call1, resultItem("r1-call")},
			want:       []string{"developer", "user", "function_call r1-call", "function_call_output r1-call"},
		},
		{
			name:       "skipped result id",
			transcript: []any{userTurn("agent 0"), call1, resultItem("r1-call")},
			skipResult: true,
			want:       []string{"developer", "user", "function_call r1-call", "function_call_output wrong"},
		},
		{
			name:       "two earlier calls",
			transcript: []any{userTurn("agent 0"), call1, resultItem("r1-call"), call2, resultItem("r2-call")},
			want: []string{
				"developer", "user",
				"function_call r1-call", "function_call_output r1-call",
				"function_call r2-call", "function_call_output r2-call",
			},
		},
		{
			name:       "skipped result id keeps the transcript",
			transcript: []any{userTurn("agent 0"), call1, resultItem("r1-call"), call2, resultItem("r2-call")},
			skipResult: true,
			want: []string{
				"developer", "user",
				"function_call r1-call", "function_call_output r1-call",
				"function_call r2-call", "function_call_output wrong",
			},
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			before := len(tc.transcript)
			body, err := buildRequest(preamble, tc.transcript, tc.skipResult)
			if err != nil {
				t.Fatalf("buildRequest: error %v", err)
			}
			if len(tc.transcript) != before {
				t.Fatalf("transcript has %d items, want %d", len(tc.transcript), before)
			}
			if out, ok := tc.transcript[before-1].(functionOutputItem); ok && out.CallID == "wrong" {
				t.Fatal("buildRequest changed the stored result id")
			}
			var got decodedRequest
			if err := json.Unmarshal(body, &got); err != nil {
				t.Fatalf("request is not JSON: %v", err)
			}
			if got.Model != modelName || !got.Stream {
				t.Fatalf("model %q stream %v, want %q and true", got.Model, got.Stream, modelName)
			}
			if keys := itemKeys(got.Input); !slices.Equal(keys, tc.want) {
				t.Fatalf("items %q, want %q", keys, tc.want)
			}
			if text := got.Input[0].Content[0].Text; text != preamble {
				t.Fatalf("developer text %q, want the preamble", text)
			}
			if text := got.Input[1].Content[0].Text; text != "agent 0" {
				t.Fatalf("user text %q, want \"agent 0\"", text)
			}
			for _, item := range got.Input[2:] {
				if item.Type == "function_call_output" && item.Output != bashOutput {
					t.Fatalf("output %q, want %q", item.Output, bashOutput)
				}
			}
		})
	}
}

func TestBuildRequestSizes(t *testing.T) {
	sizes := []int{0, 256, 1024, 16384}
	var transcript []any
	var outputs []string
	prev := 0
	for i, size := range sizes {
		callID := fmt.Sprintf("r%d-call", i+1)
		transcript = append(transcript, json.RawMessage(fmt.Sprintf(`{"type":"function_call","name":"Bash","call_id":%q,"arguments":"{\"cmd\":\"true\"}"}`, callID)))
		transcript = append(transcript, functionOutputItem{Type: "function_call_output", CallID: callID, Output: outputFor("", size)})
		outputs = append(outputs, outputFor("", size))
		body, err := buildRequest("preamble", transcript, false)
		if err != nil {
			t.Fatalf("buildRequest with %d calls: error %v", len(outputs), err)
		}
		var got decodedRequest
		if err := json.Unmarshal(body, &got); err != nil {
			t.Fatalf("request is not JSON: %v", err)
		}
		var sent []string
		for _, item := range got.Input {
			if item.Type == "function_call_output" {
				sent = append(sent, item.Output)
			}
		}
		if !slices.Equal(sent, outputs) {
			t.Fatalf("with %d calls outputs sent %d, want %d matching the sizes", len(outputs), len(sent), len(outputs))
		}
		if want := len(bashOutput) + size; len(outputs[i]) != want {
			t.Fatalf("output %d has %d bytes, want %d", i, len(outputs[i]), want)
		}
		if i > 0 && len(body)-prev < len(outputs[i]) {
			t.Fatalf("request with %d calls grew by %d bytes, want at least the %d-byte output", len(outputs), len(body)-prev, len(outputs[i]))
		}
		prev = len(body)
	}
}

func TestFillerText(t *testing.T) {
	for _, n := range []int{0, 1, 5, len(fillerLine), 2*len(fillerLine) + 3} {
		want := strings.Repeat(fillerLine, 3)[:n]
		if got := fillerText(n); got != want {
			t.Fatalf("fillerText(%d) has %d bytes, want %d matching the filler line", n, len(got), len(want))
		}
	}
}
