package null

import (
	"bytes"
	"errors"
	"io"
	"strings"
	"testing"

	"harnessbench/loadgen/codec/responses"
)

type eofReader struct {
	r   io.Reader
	eof bool
}

func (e *eofReader) Read(p []byte) (int, error) {
	n, err := e.r.Read(p)
	if err == io.EOF {
		e.eof = true
	}
	return n, err
}

type failReader struct{}

func (failReader) Read([]byte) (int, error) {
	return 0, errors.New("boom")
}

const (
	bashCall = `{"type":"function_call","name":"Bash","call_id":"r1-call","arguments":"{\"cmd\":\"true\"}"}`
	textItem = `{"type":"message"}`
	doneLine = "data: [DONE]"
)

func completed(items ...string) string {
	return `data: {"type":"response.completed","response":{"output":[` + strings.Join(items, ",") + `]}}`
}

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
			if (got.tool == nil) != (tc.want == nil) || (got.tool != nil && *got.tool != *tc.want) {
				t.Fatalf("call %+v, want %+v", got.tool, tc.want)
			}
		})
	}
}

func TestReadReplyItems(t *testing.T) {
	got, err := readReply(strings.NewReader(sse(completed(textItem, bashCall), doneLine)))
	if err != nil {
		t.Fatalf("error %v", err)
	}
	want := []string{textItem, bashCall}
	if len(got.items) != len(want) {
		t.Fatalf("items %d, want %d", len(got.items), len(want))
	}
	for i, item := range got.items {
		if string(item) != want[i] {
			t.Fatalf("item %d is %s, want %s", i, item, want[i])
		}
	}
}

func TestReadReplyDrainsBody(t *testing.T) {
	body := sse(completed(bashCall), doneLine, `data: {"type":"response.output_text.done"}`)
	r := &eofReader{r: strings.NewReader(body)}
	got, err := readReply(r)
	if err != nil {
		t.Fatalf("error %v", err)
	}
	if got.tool == nil || got.tool.CallID != "r1-call" {
		t.Fatalf("call %+v, want r1-call", got.tool)
	}
	if !r.eof {
		t.Fatal("readReply returned before the body reached EOF")
	}
}

func TestReadReplyReadError(t *testing.T) {
	tests := []struct {
		name string
		r    io.Reader
	}{
		{name: "after DONE", r: io.MultiReader(strings.NewReader(sse(completed(textItem), doneLine)), failReader{})},
		{name: "before DONE", r: io.MultiReader(strings.NewReader(sse(completed(textItem))), failReader{})},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := readReply(tc.r)
			if err == nil || !strings.Contains(err.Error(), "read stream: boom") {
				t.Fatalf("error %v, want read stream error", err)
			}
			if got.tool != nil || got.items != nil {
				t.Fatalf("reply %+v returned with error", got)
			}
		})
	}
}

func TestReadReplyFromCodec(t *testing.T) {
	calls := replyEvents(responses.Reply{ResponseID: "r7", ToolName: "Bash", Arguments: `{"cmd":"true"}`})
	got, err := readReply(bytes.NewReader(bytes.Join(calls, nil)))
	if err != nil {
		t.Fatalf("tool call: error %v", err)
	}
	want := call{Name: "Bash", CallID: "r7-call", Arguments: `{"cmd":"true"}`}
	if got.tool == nil || *got.tool != want {
		t.Fatalf("tool call %+v, want %+v", got.tool, want)
	}

	answer := replyEvents(responses.Reply{ResponseID: "r8", Text: "done"})
	got, err = readReply(bytes.NewReader(bytes.Join(answer, nil)))
	if err != nil {
		t.Fatalf("final answer: error %v", err)
	}
	if got.tool != nil {
		t.Fatalf("final answer returned call %+v, want nil", got.tool)
	}
	if len(got.items) != 1 {
		t.Fatalf("final answer has %d items, want its message item", len(got.items))
	}
}
