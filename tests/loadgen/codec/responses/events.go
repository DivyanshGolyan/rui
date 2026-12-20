package responses

import (
	"bytes"
	"encoding/json"
	"strconv"
	"unicode/utf8"
)

const (
	servedModel     = "model-a-served"
	deltaBytes      = 4
	textFrameEvents = 4
	callFrameEvents = 2
)

type Reply struct {
	ResponseID string
	Text       string
	ToolName   string
	Arguments  string
}

type Stream struct {
	reply   Reply
	msgID   string
	deltas  int
	argsIdx int
	length  int
}

func NewStream(r Reply) Stream {
	s := Stream{
		reply:   r,
		msgID:   r.ResponseID + "-m",
		deltas:  (len(r.Text) + deltaBytes - 1) / deltaBytes,
		argsIdx: -1,
	}
	s.length = s.deltas + textFrameEvents
	if r.ToolName != "" {
		s.argsIdx = s.deltas + 3
		s.length += callFrameEvents
	}
	return s
}

func (s Stream) Len() int { return s.length }

func (s Stream) ArgsIndex() int { return s.argsIdx }

func (s Stream) Append(dst []byte, k int) []byte {
	last := s.length - 1
	switch {
	case k == 0:
		return appendPayload(dst, added{Type: "response.output_item.added", OutputIndex: 0,
			Item: itemRef{Type: "message", ID: s.msgID}})
	case k <= s.deltas:
		from := (k - 1) * deltaBytes
		to := min(from+deltaBytes, len(s.reply.Text))
		return appendDelta(dst, s.msgID, from, s.reply.Text[from:to])
	case k == s.deltas+1:
		return appendPayload(dst, itemDone{Type: "response.output_item.done", OutputIndex: 0, Item: s.msgItem()})
	case k == last:
		return append(dst, "data: [DONE]\n\n"...)
	case k == last-1:
		return appendPayload(dst, completed{Type: "response.completed", Response: completedBody{
			ID: s.reply.ResponseID, Status: "completed", Model: servedModel, Output: s.output(),
			Usage: usage{Input: 7, Output: 11, Total: 18}}})
	case k == s.deltas+2:
		return appendPayload(dst, added{Type: "response.output_item.added", OutputIndex: 1,
			Item: itemRef{Type: "function_call", ID: s.callItem().ID}})
	default:
		return appendPayload(dst, itemDone{Type: "response.output_item.done", OutputIndex: 1, Item: s.callItem()})
	}
}

func (s Stream) phase() string {
	if s.reply.ToolName != "" {
		return "commentary"
	}
	return "final_answer"
}

func (s Stream) msgItem() message {
	return message{Type: "message", ID: s.msgID, Status: "completed", Role: "assistant", Phase: s.phase(),
		Content: []outputText{{Type: "output_text", Text: s.reply.Text, Annotations: noItems}}}
}

func (s Stream) callItem() functionCall {
	return functionCall{Type: "function_call", ID: s.reply.ResponseID + "-c", Status: "completed",
		Name: s.reply.ToolName, CallID: s.reply.ResponseID + "-call", Arguments: s.reply.Arguments}
}

func (s Stream) output() []any {
	out := []any{s.msgItem()}
	if s.reply.ToolName != "" {
		out = append(out, s.callItem())
	}
	return out
}

var noItems = []struct{}{}

type added struct {
	Type        string  `json:"type"`
	OutputIndex int     `json:"output_index"`
	Item        itemRef `json:"item"`
}

type itemRef struct {
	Type string `json:"type"`
	ID   string `json:"id"`
}

type itemDone struct {
	Type        string `json:"type"`
	OutputIndex int    `json:"output_index"`
	Item        any    `json:"item"`
}

type message struct {
	Type    string       `json:"type"`
	ID      string       `json:"id"`
	Status  string       `json:"status"`
	Role    string       `json:"role"`
	Phase   string       `json:"phase"`
	Content []outputText `json:"content"`
}

type outputText struct {
	Type        string     `json:"type"`
	Text        string     `json:"text"`
	Annotations []struct{} `json:"annotations"`
}

type functionCall struct {
	Type      string `json:"type"`
	ID        string `json:"id"`
	Status    string `json:"status"`
	Name      string `json:"name"`
	CallID    string `json:"call_id"`
	Arguments string `json:"arguments"`
}

type completed struct {
	Type     string        `json:"type"`
	Response completedBody `json:"response"`
}

type completedBody struct {
	ID     string `json:"id"`
	Status string `json:"status"`
	Model  string `json:"model"`
	Output []any  `json:"output"`
	Usage  usage  `json:"usage"`
}

type usage struct {
	Input  int `json:"input_tokens"`
	Output int `json:"output_tokens"`
	Total  int `json:"total_tokens"`
}

func appendDelta(dst []byte, msgID string, seq int, text string) []byte {
	dst = append(dst, `data: {"type":"response.output_text.delta","sequence_number":`...)
	dst = strconv.AppendInt(dst, int64(seq), 10)
	dst = append(dst, `,"output_index":0,"item_id":`...)
	dst = appendString(dst, msgID)
	dst = append(dst, `,"content_index":0,"delta":`...)
	dst = appendString(dst, text)
	return append(dst, ",\"logprobs\":[]}\n\n"...)
}

func appendString(dst []byte, s string) []byte {
	for i := 0; i < len(s); i++ {
		if s[i] >= utf8.RuneSelf {
			return append(dst, encodeJSON(s)...)
		}
	}
	dst = append(dst, '"')
	start := 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c >= 0x20 && c != '"' && c != '\\' {
			continue
		}
		dst = append(dst, s[start:i]...)
		start = i + 1
		switch c {
		case '"', '\\':
			dst = append(dst, '\\', c)
		case '\b':
			dst = append(dst, '\\', 'b')
		case '\f':
			dst = append(dst, '\\', 'f')
		case '\n':
			dst = append(dst, '\\', 'n')
		case '\r':
			dst = append(dst, '\\', 'r')
		case '\t':
			dst = append(dst, '\\', 't')
		default:
			const hex = "0123456789abcdef"
			dst = append(dst, '\\', 'u', '0', '0', hex[c>>4], hex[c&0xF])
		}
	}
	dst = append(dst, s[start:]...)
	return append(dst, '"')
}

func appendPayload(dst []byte, payload any) []byte {
	dst = append(dst, "data: "...)
	dst = append(dst, encodeJSON(payload)...)
	return append(dst, "\n\n"...)
}

func encodeJSON(v any) []byte {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		panic(err)
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
}
