package anthropic

import (
	"encoding/json"
	"strconv"

	"harnessbench/loadgen/codec"
)

const (
	deltaBytes   = 4
	inputTokens  = 7
	outputTokens = 11
	messageID    = "msg_"
	toolID       = "toolu_"
)

type Codec struct{}

func (Codec) Header(responseID string) [][2]string {
	return [][2]string{
		{"content-type", "text/event-stream"},
		{"request-id", "req_" + responseID},
	}
}

func (Codec) Stream(r codec.Reply) codec.Stream { return newStream(r) }

type stream struct {
	reply  codec.Reply
	deltas int
	tool   bool
}

func newStream(r codec.Reply) stream {
	return stream{reply: r, deltas: (len(r.Text) + deltaBytes - 1) / deltaBytes, tool: r.ToolName != ""}
}

const (
	openEvents = 3
	toolEvents = 4
	endEvents  = 2
)

func (s stream) textStop() int { return openEvents + s.deltas }

func (s stream) Len() int {
	n := s.textStop() + 1 + endEvents
	if s.tool {
		n += toolEvents
	}
	return n
}

func (s stream) End() int { return s.Len() - 1 }

func (s stream) Pace(k int) (at, of int) {
	of = s.deltas + 2
	switch {
	case k < openEvents:
		return 0, of
	case k < s.textStop():
		return k - openEvents + 1, of
	case k == s.textStop():
		return s.deltas + 1, of
	}
	return of, of
}

func (s stream) ArgsIndex() int {
	if !s.tool {
		return -1
	}
	return s.textStop() + 3
}

func (s stream) Append(dst []byte, k int) []byte {
	stop := s.textStop()
	switch {
	case k == 0:
		m := s.message()
		m.Content, m.StopReason, m.Usage.Output = []any{}, nil, 1
		return appendEvent(dst, "message_start", messageStart{Type: "message_start", Message: m})
	case k == 1:
		return appendEvent(dst, "content_block_start", blockStart{Type: "content_block_start", Index: 0, Block: textBlock{Type: "text"}})
	case k == 2:
		return append(dst, "event: ping\ndata: {\"type\":\"ping\"}\n\n"...)
	case k < stop:
		from := (k - openEvents) * deltaBytes
		return appendTextDelta(dst, s.reply.Text[from:min(from+deltaBytes, len(s.reply.Text))])
	case k == stop:
		return appendStop(dst, 0)
	case k == s.Len()-1:
		return append(dst, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"...)
	case k == s.Len()-2:
		return appendEvent(dst, "message_delta", messageDelta{Type: "message_delta",
			Delta: stopDelta{StopReason: s.stopReason()}, Usage: outputUsage{Output: outputTokens}})
	case k == stop+1:
		return appendEvent(dst, "content_block_start", blockStart{Type: "content_block_start", Index: 1,
			Block: s.toolBlock(json.RawMessage("{}"))})
	case k == stop+2:
		return appendInputDelta(dst, "")
	case k == stop+3:
		return appendInputDelta(dst, s.reply.Arguments)
	default:
		return appendStop(dst, 1)
	}
}

func (s stream) stopReason() string {
	if s.tool {
		return "tool_use"
	}
	return "end_turn"
}

func (s stream) toolBlock(input json.RawMessage) toolUse {
	return toolUse{Type: "tool_use", ID: toolID + s.reply.ResponseID, Name: s.reply.ToolName, Input: input}
}

func (s stream) message() message {
	reason := s.stopReason()
	content := []any{textBlock{Type: "text", Text: s.reply.Text}}
	if s.tool {
		content = append(content, s.toolBlock(json.RawMessage(s.reply.Arguments)))
	}
	return message{ID: messageID + s.reply.ResponseID, Type: "message", Role: "assistant", Model: s.reply.Model,
		Content: content, StopReason: &reason, Usage: usage{Input: inputTokens, Output: outputTokens}}
}

func (Codec) Message(r codec.Reply) []byte { return codec.JSON(newStream(r).message()) }

func (Codec) Models(id string) []byte {
	return codec.JSON(map[string]any{
		"data": []any{map[string]any{"type": "model", "id": id, "display_name": id,
			"created_at": "2026-01-01T00:00:00Z"}},
		"has_more": false, "first_id": id, "last_id": id})
}

type message struct {
	ID           string  `json:"id"`
	Type         string  `json:"type"`
	Role         string  `json:"role"`
	Model        string  `json:"model"`
	Content      []any   `json:"content"`
	StopReason   *string `json:"stop_reason"`
	StopSequence *string `json:"stop_sequence"`
	Usage        usage   `json:"usage"`
}

type usage struct {
	Input         int `json:"input_tokens"`
	CacheCreation int `json:"cache_creation_input_tokens"`
	CacheRead     int `json:"cache_read_input_tokens"`
	Output        int `json:"output_tokens"`
}

type messageStart struct {
	Type    string  `json:"type"`
	Message message `json:"message"`
}

type textBlock struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

type toolUse struct {
	Type  string          `json:"type"`
	ID    string          `json:"id"`
	Name  string          `json:"name"`
	Input json.RawMessage `json:"input"`
}

type blockStart struct {
	Type  string `json:"type"`
	Index int    `json:"index"`
	Block any    `json:"content_block"`
}

type messageDelta struct {
	Type  string      `json:"type"`
	Delta stopDelta   `json:"delta"`
	Usage outputUsage `json:"usage"`
}

type stopDelta struct {
	StopReason   string  `json:"stop_reason"`
	StopSequence *string `json:"stop_sequence"`
}

type outputUsage struct {
	Output int `json:"output_tokens"`
}

func appendEvent(dst []byte, name string, payload any) []byte {
	dst = append(dst, "event: "...)
	dst = append(dst, name...)
	dst = append(dst, "\ndata: "...)
	dst = append(dst, codec.JSON(payload)...)
	return append(dst, "\n\n"...)
}

func appendTextDelta(dst []byte, text string) []byte {
	dst = append(dst, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":"...)
	dst = codec.AppendString(dst, text)
	return append(dst, "}}\n\n"...)
}

func appendInputDelta(dst []byte, partial string) []byte {
	dst = append(dst, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":"...)
	dst = codec.AppendString(dst, partial)
	return append(dst, "}}\n\n"...)
}

func appendStop(dst []byte, index int) []byte {
	dst = append(dst, "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":"...)
	dst = strconv.AppendInt(dst, int64(index), 10)
	return append(dst, "}\n\n"...)
}
