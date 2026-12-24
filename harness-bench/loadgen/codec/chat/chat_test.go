package chat

import (
	"encoding/json"
	"reflect"
	"slices"
	"strings"
	"testing"

	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
)

type chunk struct {
	ID      string `json:"id"`
	Object  string `json:"object"`
	Model   string `json:"model"`
	Choices []struct {
		Delta struct {
			Role      string `json:"role"`
			Content   string `json:"content"`
			ToolCalls []struct {
				Index    int      `json:"index"`
				ID       string   `json:"id"`
				Type     string   `json:"type"`
				Function function `json:"function"`
			} `json:"tool_calls"`
		} `json:"delta"`
		FinishReason *string `json:"finish_reason"`
	} `json:"choices"`
	Usage *usage `json:"usage"`
}

func TestStreamOrder(t *testing.T) {
	cases := []struct {
		name  string
		reply codec.Reply
		want  []string
		pace  []int
		args  int
	}{
		{"answer", codec.Reply{ResponseID: "r1", Model: "m", Text: "abcdefgh"},
			[]string{"role", "text", "text", "stop", "done"}, []int{0, 1, 2, 3, 4}, -1},
		{"tool with usage", codec.Reply{ResponseID: "r2", Model: "m", Text: "abcd", ToolName: "Bash", Arguments: `{"command":"ls"}`, StreamUsage: true},
			[]string{"role", "text", "call", "call", "tool_calls", "usage", "done"}, []int{0, 1, 3, 3, 3, 3, 3}, 3},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := Codec{}.Stream(tc.reply)
			var kinds []string
			var pace []int
			var text, args, call strings.Builder
			for k := range s.Len() {
				at, of := s.Pace(k)
				if of != len(tc.reply.Text)/4+2 {
					t.Errorf("event %d pace of %d", k, of)
				}
				pace = append(pace, at)
				raw := string(s.Append(nil, k))
				body, ok := strings.CutPrefix(raw, "data: ")
				body, end := strings.CutSuffix(body, "\n\n")
				if body == "[DONE]" {
					kinds = append(kinds, "done")
					continue
				}
				var c chunk
				if !ok || !end || json.Unmarshal([]byte(body), &c) != nil ||
					c.ID != "chatcmpl-"+tc.reply.ResponseID || c.Object != "chat.completion.chunk" || c.Model != "m" {
					t.Fatalf("event %d is not a chunk: %q", k, raw)
				}
				if len(c.Choices) == 0 {
					if c.Usage == nil || *c.Usage != totalUsage {
						t.Errorf("usage %+v", c.Usage)
					}
					kinds = append(kinds, "usage")
					continue
				}
				if strings.Contains(body, `"usage":null`) != tc.reply.StreamUsage {
					t.Errorf("event %d usage field: %s", k, body)
				}
				d := c.Choices[0].Delta
				text.WriteString(d.Content)
				for _, tool := range d.ToolCalls {
					call.WriteString(tool.ID + tool.Type + tool.Function.Name)
					args.WriteString(tool.Function.Arguments)
				}
				switch {
				case c.Choices[0].FinishReason != nil:
					kinds = append(kinds, *c.Choices[0].FinishReason)
				case d.Role != "":
					kinds = append(kinds, "role")
				case d.ToolCalls != nil:
					kinds = append(kinds, "call")
				default:
					kinds = append(kinds, "text")
				}
			}
			if !slices.Equal(kinds, tc.want) || !slices.Equal(pace, tc.pace) {
				t.Fatalf("events %v\npace %v", kinds, pace)
			}
			if s.End() != s.Len()-1 || s.ArgsIndex() != tc.args || text.String() != tc.reply.Text || args.String() != tc.reply.Arguments {
				t.Errorf("end %d args %d text %q args %q", s.End(), s.ArgsIndex(), text.String(), args.String())
			}
			if tc.args >= 0 && call.String() != tc.reply.ResponseID+"-callfunctionBash" {
				t.Errorf("tool call %q", call.String())
			}
		})
	}
}

func TestMessage(t *testing.T) {
	var got completion
	raw := Codec{}.Message(codec.Reply{ResponseID: "r1", Model: "m", Text: "hi", ToolName: "Bash", Arguments: `{}`})
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	c := got.Choices[0]
	if got.Object != "chat.completion" || c.FinishReason != "tool_calls" || c.Message.Content != "hi" ||
		c.Message.ToolCalls[0].ID != "r1-call" || c.Message.ToolCalls[0].Function != (function{"Bash", `{}`}) {
		t.Errorf("message %s", raw)
	}
}

func TestScan(t *testing.T) {
	text := func(s string) core.Part { return core.Part{Text: s} }
	result := func(id, out string) core.Part { return core.Part{Result: &core.Result{CallID: id, Output: out}} }
	body := `{"model":"local","stream":true,"stream_options":{"include_usage":true},"tools":[{},{}],
	"messages":[
	{"role":"system","content":"You are"},
	{"role":"developer","content":[{"type":"text","text":"careful"}]},
	{"role":"user","content":"first"},
	{"role":"assistant","content":null,"tool_calls":[{"id":"r1-call","type":"function","function":{"name":"Bash","arguments":"{}"}}]},
	{"role":"tool","tool_call_id":"r1-call","content":"ok"},
	{"role":"tool","tool_call_id":"r2-call","content":[{"type":"text","text":"a"},{"type":"text","text":"b"}]},
	{"role":"user","content":[{"type":"text","text":"next"}]}]}`
	req, err := Codec{}.Scan(strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	want := []core.Part{text("first"), result("r1-call", "ok"), result("r2-call", "ab"), text("next")}
	if !reflect.DeepEqual(req.Parts, want) {
		t.Errorf("parts %+v", req.Parts)
	}
	if req.Model != "local" || !req.Stream || !req.StreamUsage || req.Tools != 2 || req.SystemText() != "You are\ncareful\n" || req.Bytes != len(body) {
		t.Errorf("request %+v", req)
	}
	for _, bad := range []string{`{}`, `{"messages":{}}`, `{"messages":[]}`, `[]`} {
		if _, err := (Codec{}).Scan(strings.NewReader(bad)); err == nil {
			t.Errorf("%s: no error", bad)
		}
	}
}
