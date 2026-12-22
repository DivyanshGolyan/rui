package responses

import (
	"strconv"

	"harnessbench/loadgen/codec"
)

const (
	servedModel     = "model-a-served"
	deltaBytes      = 4
	textFrameEvents = 4
	callFrameEvents = 2
)

type Stream struct {
	reply   codec.Reply
	msgID   string
	deltas  int
	argsIdx int
	length  int
}

func NewStream(r codec.Reply) Stream {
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

func (s Stream) End() int { return s.length - 2 }

func (s Stream) Pace(k int) (at, of int) { return min(k, s.deltas+2), s.deltas + 2 }

func (s Stream) Append(dst []byte, k int) []byte {
	last := s.length - 1
	switch {
	case k == 0:
		item := s.msgItem()
		item.Status = "in_progress"
		item.Content = []outputText{}
		return appendPayload(dst, itemEvent{Type: "response.output_item.added", OutputIndex: 0, Item: item})
	case k <= s.deltas:
		from := (k - 1) * deltaBytes
		to := min(from+deltaBytes, len(s.reply.Text))
		return appendDelta(dst, s.msgID, from, s.reply.Text[from:to])
	case k == s.deltas+1:
		return appendPayload(dst, itemEvent{Type: "response.output_item.done", OutputIndex: 0, Item: s.msgItem()})
	case k == last:
		return append(dst, "data: [DONE]\n\n"...)
	case k == last-1:
		return appendPayload(dst, completed{Type: "response.completed", Response: completedBody{
			ID: s.reply.ResponseID, Status: "completed", Model: servedModel, Output: s.output(),
			Usage: usage{Input: 7, Output: 11, Total: 18}}})
	case k == s.deltas+2:
		item := s.callItem()
		item.Status = "in_progress"
		item.Arguments = ""
		return appendPayload(dst, itemEvent{Type: "response.output_item.added", OutputIndex: 1, Item: item})
	default:
		return appendPayload(dst, itemEvent{Type: "response.output_item.done", OutputIndex: 1, Item: s.callItem()})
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

type itemEvent struct {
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
	dst = codec.AppendString(dst, msgID)
	dst = append(dst, `,"content_index":0,"delta":`...)
	dst = codec.AppendString(dst, text)
	return append(dst, ",\"logprobs\":[]}\n\n"...)
}

func appendPayload(dst []byte, payload any) []byte {
	dst = append(dst, "data: "...)
	dst = append(dst, codec.JSON(payload)...)
	return append(dst, "\n\n"...)
}
