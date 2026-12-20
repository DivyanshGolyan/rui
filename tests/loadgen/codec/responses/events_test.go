package responses

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// golden is one case written by testdata/gen_golden.py: the Python reference's reply as the
// SSE bytes it sends, split into events by event_lengths.
type golden struct {
	ResponseID  string `json:"response_id"`
	ReplyLine   string `json:"reply_line"`
	ReplyBytes  int    `json:"reply_bytes"`
	ToolName    string `json:"tool_name"`
	Arguments   string `json:"arguments"`
	ArgsIndex   int    `json:"args_index"`
	EventLength []int  `json:"event_lengths"`
}

func TestEventsMatchPython(t *testing.T) {
	for _, name := range []string{"answer-128", "bash-430", "skill-256"} {
		t.Run(name, func(t *testing.T) {
			meta, err := os.ReadFile(filepath.Join("testdata", name+".json"))
			if err != nil {
				t.Fatal(err)
			}
			var g golden
			if err := json.Unmarshal(meta, &g); err != nil {
				t.Fatal(err)
			}
			want, err := os.ReadFile(filepath.Join("testdata", name+".sse"))
			if err != nil {
				t.Fatal(err)
			}

			s := NewStream(Reply{
				ResponseID: g.ResponseID,
				Text:       Text(g.ReplyLine, g.ReplyBytes),
				ToolName:   g.ToolName,
				Arguments:  g.Arguments,
			})
			if s.Len() != len(g.EventLength) {
				t.Fatalf("got %d events, want %d", s.Len(), len(g.EventLength))
			}
			if s.ArgsIndex() != g.ArgsIndex {
				t.Errorf("argsIndex = %d, want %d", s.ArgsIndex(), g.ArgsIndex)
			}
			rest := want
			for k := range s.Len() {
				event := s.Append(nil, k)
				n := g.EventLength[k]
				if n > len(rest) {
					t.Fatalf("event %d: golden ends early", k)
				}
				if !bytes.Equal(event, rest[:n]) {
					t.Fatalf("event %d differs:\n got %q\nwant %q", k, event, rest[:n])
				}
				rest = rest[n:]
			}
			if len(rest) != 0 {
				t.Errorf("golden has %d bytes after the last event", len(rest))
			}
		})
	}
}

func TestEventsOrder(t *testing.T) {
	const line = "abcdefgh"
	tests := []struct {
		name      string
		reply     Reply
		wantTypes []string
		wantArgs  int
	}{
		{
			name:  "answer",
			reply: Reply{ResponseID: "r1", Text: line[:5]},
			wantTypes: []string{
				"response.output_item.added", "response.output_text.delta", "response.output_text.delta",
				"response.output_item.done", "response.completed", "[DONE]",
			},
			wantArgs: -1,
		},
		{
			name:  "tool call",
			reply: Reply{ResponseID: "r2", Text: line[:4], ToolName: "skill", Arguments: "{}"},
			wantTypes: []string{
				"response.output_item.added", "response.output_text.delta",
				"response.output_item.done", "response.output_item.added",
				"response.output_item.done", "response.completed", "[DONE]",
			},
			wantArgs: 4,
		},
		{
			name:  "empty text",
			reply: Reply{ResponseID: "r3", Text: ""},
			wantTypes: []string{
				"response.output_item.added", "response.output_item.done", "response.completed", "[DONE]",
			},
			wantArgs: -1,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			s := NewStream(tt.reply)
			if s.Len() != len(tt.wantTypes) {
				t.Fatalf("got %d events, want %d", s.Len(), len(tt.wantTypes))
			}
			for k := range s.Len() {
				if event := s.Append(nil, k); !bytes.Contains(event, []byte(tt.wantTypes[k])) {
					t.Errorf("event %d = %q, want it to mention %q", k, event, tt.wantTypes[k])
				}
			}
			if s.ArgsIndex() != tt.wantArgs {
				t.Errorf("argsIndex = %d, want %d", s.ArgsIndex(), tt.wantArgs)
			}
		})
	}
}

func TestAppendReusedBufferMatchesNil(t *testing.T) {
	replies := []Reply{
		{ResponseID: "r1", Text: Text("Reviewed the module; ", 300)},
		{ResponseID: "r2", Text: Text("abc\"\\<&\t\n", 37), ToolName: "Bash", Arguments: `{"cmd":"true"}`},
		{ResponseID: "r3", Text: ""},
	}
	for _, r := range replies {
		t.Run(r.ResponseID, func(t *testing.T) {
			s := NewStream(r)
			buf := make([]byte, 0, 64)
			for k := range s.Len() {
				want := s.Append(nil, k)
				buf = s.Append(buf[:0], k)
				if !bytes.Equal(buf, want) {
					t.Fatalf("event %d into reused buffer = %q, want %q", k, buf, want)
				}
			}
		})
	}
}

// refDelta is a text delta event as a struct, the form the events were once encoded from.
type refDelta struct {
	Type           string     `json:"type"`
	SequenceNumber int        `json:"sequence_number"`
	OutputIndex    int        `json:"output_index"`
	ItemID         string     `json:"item_id"`
	ContentIndex   int        `json:"content_index"`
	Delta          string     `json:"delta"`
	Logprobs       []struct{} `json:"logprobs"`
}

// refEvent is the reference encoding of payload: the struct encoder, HTML escaping off.
func refEvent(t *testing.T, payload any) []byte {
	t.Helper()
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(payload); err != nil {
		t.Fatal(err)
	}
	return []byte("data: " + strings.TrimSuffix(buf.String(), "\n") + "\n\n")
}

func TestDeltaMatchesStructEncoder(t *testing.T) {
	tests := []struct {
		name string
		text string
	}{
		{"quotes and backslash", `a"b\c"d\\e`},
		{"html characters", "<tag> & </tag>"},
		{"tab and newline", "one\ttwo\nthree\r\n"},
		{"control bytes", "\x00\x01\x08\x0c\x1f\x7f"},
		{"non-ascii", "héllo wörld ✓"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			const id = "r9"
			s := NewStream(Reply{ResponseID: id, Text: tt.text})
			for i := 0; i < s.deltas; i++ {
				from := i * deltaBytes
				to := min(from+deltaBytes, len(tt.text))
				want := refEvent(t, refDelta{Type: "response.output_text.delta", SequenceNumber: from,
					ItemID: id + "-m", Delta: tt.text[from:to], Logprobs: noItems})
				if got := s.Append(nil, i+1); !bytes.Equal(got, want) {
					t.Fatalf("delta %d = %q, want %q", i, got, want)
				}
			}
		})
	}
}

func BenchmarkAppendDelta(b *testing.B) {
	s := NewStream(Reply{ResponseID: "r1", Text: Text("Reviewed the module and updated the failing case; ", 4096)})
	buf := make([]byte, 0, 256)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		buf = s.Append(buf[:0], 1+i%s.deltas)
	}
	if len(buf) == 0 {
		b.Fatal("no event appended")
	}
}
