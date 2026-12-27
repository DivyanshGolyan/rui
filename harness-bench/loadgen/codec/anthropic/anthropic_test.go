package anthropic

import (
	"encoding/json"
	"reflect"
	"slices"
	"strings"
	"testing"

	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
)

type event struct {
	name string
	data map[string]any
}

func events(t *testing.T, s codec.Stream) []event {
	t.Helper()
	var out []event
	for k := range s.Len() {
		raw := string(s.Append(nil, k))
		head, rest, ok := strings.Cut(raw, "\ndata: ")
		body, end := strings.CutSuffix(rest, "\n\n")
		name, named := strings.CutPrefix(head, "event: ")
		var data map[string]any
		if !ok || !end || !named || json.Unmarshal([]byte(body), &data) != nil || data["type"] != name {
			t.Fatalf("event %d is not an SSE event with a matching type: %q", k, raw)
		}
		out = append(out, event{name, data})
	}
	return out
}

func TestStreamOrder(t *testing.T) {
	cases := []struct {
		name  string
		reply codec.Reply
		want  []string
		stop  string
		pace  []int
		args  int
	}{
		{"answer", codec.Reply{ResponseID: "r1", Model: "m", Text: "abcdefgh"},
			[]string{"message_start", "content_block_start", "ping", "content_block_delta", "content_block_delta",
				"content_block_stop", "message_delta", "message_stop"},
			"end_turn", []int{0, 0, 0, 1, 2, 3, 4, 4}, -1},
		{"tool", codec.Reply{ResponseID: "r2", Model: "m", Text: "abcd", ToolName: "Bash", Arguments: `{"command":"ls"}`},
			[]string{"message_start", "content_block_start", "ping", "content_block_delta", "content_block_stop",
				"content_block_start", "content_block_delta", "content_block_delta", "content_block_stop",
				"message_delta", "message_stop"},
			"tool_use", []int{0, 0, 0, 1, 2, 3, 3, 3, 3, 3, 3}, 7},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := Codec{}.Stream(tc.reply)
			got := events(t, s)
			var names []string
			var pace []int
			var text, args strings.Builder
			for k, e := range got {
				names = append(names, e.name)
				at, of := s.Pace(k)
				if of != len(tc.reply.Text)/4+2 {
					t.Errorf("event %d pace of %d", k, of)
				}
				pace = append(pace, at)
				if d, ok := e.data["delta"].(map[string]any); ok && d["type"] != nil {
					part, _ := d["text"].(string)
					text.WriteString(part)
					partial, _ := d["partial_json"].(string)
					args.WriteString(partial)
				}
			}
			if !slices.Equal(names, tc.want) || !slices.Equal(pace, tc.pace) {
				t.Fatalf("events %v\npace %v", names, pace)
			}
			if s.End() != s.Len()-1 || s.ArgsIndex() != tc.args || text.String() != tc.reply.Text || args.String() != tc.reply.Arguments {
				t.Errorf("end %d args %d text %q args %q", s.End(), s.ArgsIndex(), text.String(), args.String())
			}
			delta := got[len(got)-2].data["delta"].(map[string]any)
			if delta["stop_reason"] != tc.stop {
				t.Errorf("stop_reason %v", delta["stop_reason"])
			}
			if id := got[0].data["message"].(map[string]any)["id"]; id != "msg_"+tc.reply.ResponseID {
				t.Errorf("message id %v", id)
			}
			if tc.args >= 0 {
				block := got[5].data["content_block"].(map[string]any)
				if block["id"] != "toolu_"+tc.reply.ResponseID || block["name"] != "Bash" {
					t.Errorf("tool block %v", block)
				}
			}
		})
	}
}

func TestScan(t *testing.T) {
	text := func(s string) core.Part { return core.Part{Text: s} }
	result := func(id, out string) core.Part { return core.Part{Result: &core.Result{CallID: id, Output: out}} }
	body := `{"model":"claude-x","stream":true,"system":[{"type":"text","text":"You are"}],"tools":[{},{}],
	"messages":[
	{"role":"user","content":"first"},
	{"role":"assistant","content":[{"type":"tool_use","id":"toolu_r1","name":"Bash","input":{}}]},
	{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_r1","content":"ok"},{"type":"text","text":"<system-reminder>x</system-reminder>"}]},
	{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_r2","content":[{"type":"text","text":"a"},{"type":"text","text":"b"}]},{"type":"tool_result","tool_use_id":"other"}]}]}`
	req, err := Codec{}.Scan(strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	want := []core.Part{text("first"), result("r1-call", "ok"), text("<system-reminder>x</system-reminder>"),
		result("r2-call", "ab"), result("other", "")}
	if !reflect.DeepEqual(req.Parts, want) {
		t.Errorf("parts %+v", req.Parts)
	}
	if req.Model != "claude-x" || !req.Stream || req.Tools != 2 || req.SystemText() != "You are\n" || req.Bytes != len(body) {
		t.Errorf("request %+v", req)
	}
	for _, bad := range []string{`{}`, `{"messages":{}}`, `{"messages":[]}`, `[]`} {
		if _, err := (Codec{}).Scan(strings.NewReader(bad)); err == nil {
			t.Errorf("%s: no error", bad)
		}
	}
}

func TestScanRequiresToolUsePrefixForCallIDs(t *testing.T) {
	body := `{"messages":[{"role":"user","content":[
		{"type":"text","text":"go"},
		{"type":"tool_result","tool_use_id":"toolu_r1","content":"ok"},
		{"type":"tool_result","tool_use_id":"r1-call","content":"ok"},
		{"type":"tool_result","content":"ok"}]}]}`
	req, err := Codec{}.Scan(strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	want := []core.Result{{CallID: "r1-call", Output: "ok"}, {Output: "ok"}, {Output: "ok"}}
	if got := req.Latest().Results; !slices.Equal(got, want) {
		t.Errorf("results %+v, want %+v", got, want)
	}
}
