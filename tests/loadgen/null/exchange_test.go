package null

import (
	"bytes"
	"strings"
	"testing"

	"rui/tests/loadgen/codec/responses"
)

const (
	bashCall = `{"type":"function_call","name":"Bash","call_id":"r1-call","arguments":"{\"cmd\":\"true\"}"}`
	textItem = `{"type":"message"}`
	doneLine = "data: [DONE]"
)

// completed is a response.completed frame whose output holds the given items.
func completed(items ...string) string {
	return `data: {"type":"response.completed","response":{"output":[` + strings.Join(items, ",") + `]}}`
}

// sse joins frames into an SSE body, each frame ending with a blank line.
func sse(frames ...string) string {
	var b strings.Builder
	for _, f := range frames {
		b.WriteString(f)
		b.WriteString("\n\n")
	}
	return b.String()
}

func TestReadReply(t *testing.T) {
	toolCall := &call{Name: "Bash", CallID: "r1-call", Arguments: `{"cmd":"true"}`}
	tests := []struct {
		name    string
		body    string
		want    *call
		wantErr string
	}{
		{name: "final answer", body: sse(completed(textItem), doneLine)},
		{name: "tool call", body: sse(completed(bashCall), doneLine), want: toolCall},
		{
			name: "other events are ignored",
			body: sse(`event: response.created`+"\n"+`data: {"type":"response.created"}`, completed(bashCall), doneLine),
			want: toolCall,
		},
		{name: "two calls", body: sse(completed(bashCall, bashCall), doneLine), wantErr: "more than one function call"},
		{name: "no DONE", body: sse(completed(bashCall)), wantErr: "stream ended before [DONE]"},
		{name: "DONE without completed", body: sse(doneLine), wantErr: "without response.completed"},
		{name: "bad event", body: sse("data: {nope", doneLine), wantErr: "decode stream event"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := readReply(strings.NewReader(tc.body))
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("error %v, want one containing %q", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("error %v", err)
			}
			if (got == nil) != (tc.want == nil) || (got != nil && *got != *tc.want) {
				t.Fatalf("call %+v, want %+v", got, tc.want)
			}
		})
	}
}

// TestReadReplyFromCodec checks that readReply understands the frames the codec writes.
func TestReadReplyFromCodec(t *testing.T) {
	calls := replyEvents(responses.Reply{ResponseID: "r7", ToolName: "Bash", Arguments: `{"cmd":"true"}`})
	got, err := readReply(bytes.NewReader(bytes.Join(calls, nil)))
	if err != nil {
		t.Fatalf("tool call: error %v", err)
	}
	want := call{Name: "Bash", CallID: "r7-call", Arguments: `{"cmd":"true"}`}
	if got == nil || *got != want {
		t.Fatalf("tool call %+v, want %+v", got, want)
	}

	answer := replyEvents(responses.Reply{ResponseID: "r8", Text: "done"})
	got, err = readReply(bytes.NewReader(bytes.Join(answer, nil)))
	if err != nil {
		t.Fatalf("final answer: error %v", err)
	}
	if got != nil {
		t.Fatalf("final answer returned call %+v, want nil", got)
	}
}
