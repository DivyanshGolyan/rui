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

func TestBuildRequest(t *testing.T) {
	const preamble = "preamble"
	oneCall := []call{{Name: "Bash", CallID: "r1-call", Arguments: `{"cmd":"true"}`}}
	twoCalls := []call{
		{Name: "Bash", CallID: "r1-call", Arguments: `{"cmd":"true"}`},
		{Name: "Bash", CallID: "r2-call", Arguments: `{"cmd":"false"}`},
	}
	tests := []struct {
		name       string
		calls      []call
		skipResult bool
		want       []string
	}{
		{name: "first request", want: []string{"developer", "user"}},
		{
			name:  "one earlier call",
			calls: oneCall,
			want:  []string{"developer", "user", "function_call r1-call", "function_call_output r1-call"},
		},
		{
			name:       "skipped result id",
			calls:      oneCall,
			skipResult: true,
			want:       []string{"developer", "user", "function_call r1-call", "function_call_output wrong"},
		},
		{
			name:  "two earlier calls",
			calls: twoCalls,
			want: []string{
				"developer", "user",
				"function_call r1-call", "function_call_output r1-call",
				"function_call r2-call", "function_call_output r2-call",
			},
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			body, err := buildRequest(preamble, "agent 0", tc.calls, slices.Repeat([]string{bashOutput}, len(tc.calls)), tc.skipResult)
			if err != nil {
				t.Fatalf("buildRequest: error %v", err)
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
			calls := 0
			for _, item := range got.Input[2:] {
				switch item.Type {
				case "function_call":
					if want := tc.calls[calls]; item.Name != want.Name || item.CallID != want.CallID || item.Args != want.Arguments {
						t.Fatalf("function_call %+v, want %+v", item, want)
					}
					calls++
				case "function_call_output":
					if item.Output != bashOutput {
						t.Fatalf("output %q, want %q", item.Output, bashOutput)
					}
				}
			}
		})
	}
}

func TestBuildRequestSizes(t *testing.T) {
	sizes := []int{0, 256, 1024, 16384}
	var calls []call
	var outputs []string
	prev := 0
	for i, size := range sizes {
		calls = append(calls, call{Name: "Bash", CallID: fmt.Sprintf("r%d-call", i+1), Arguments: `{"cmd":"true"}`})
		outputs = append(outputs, outputFor(size))
		body, err := buildRequest("preamble", "agent 0", calls, outputs, false)
		if err != nil {
			t.Fatalf("buildRequest with %d calls: error %v", len(calls), err)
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
			t.Fatalf("with %d calls outputs sent %d, want %d matching the sizes", len(calls), len(sent), len(outputs))
		}
		if want := len(bashOutput) + size; len(outputs[i]) != want {
			t.Fatalf("output %d has %d bytes, want %d", i, len(outputs[i]), want)
		}
		if i > 0 && len(body)-prev < len(outputs[i]) {
			t.Fatalf("request with %d calls grew by %d bytes, want at least the %d-byte output", len(calls), len(body)-prev, len(outputs[i]))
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
