package chat

import "harnessbench/loadgen/codec"

const (
	deltaBytes   = 4
	inputTokens  = 7
	outputTokens = 11
	completionID = "chatcmpl-"
)

type Codec struct{}

func (Codec) Header(responseID string) [][2]string {
	return [][2]string{
		{"content-type", "text/event-stream"},
		{"x-request-id", responseID},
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
	toolEvents = 2
	endEvents  = 2
)

func (s stream) finish() int {
	k := 1 + s.deltas
	if s.tool {
		k += toolEvents
	}
	return k
}

func (s stream) Len() int {
	n := s.finish() + endEvents
	if s.reply.StreamUsage {
		n++
	}
	return n
}

func (s stream) End() int { return s.Len() - 1 }

func (s stream) Pace(k int) (at, of int) {
	of = s.deltas + 2
	switch {
	case k <= s.deltas:
		return k, of
	case !s.tool && k == s.finish():
		return s.deltas + 1, of
	}
	return of, of
}

func (s stream) ArgsIndex() int {
	if !s.tool {
		return -1
	}
	return s.deltas + 2
}

func (s stream) Append(dst []byte, k int) []byte {
	switch {
	case k == s.Len()-1:
		return append(dst, "data: [DONE]\n\n"...)
	case k > s.finish():
		dst = s.appendHead(dst)
		dst = append(dst, `[],"usage":`...)
		dst = append(dst, codec.JSON(totalUsage)...)
		return append(dst, "}\n\n"...)
	}
	dst = s.appendHead(dst)
	dst = append(dst, `[{"index":0,"delta":`...)
	reason := "null"
	switch {
	case k == 0:
		dst = append(dst, `{"role":"assistant","content":""}`...)
	case k <= s.deltas:
		from := (k - 1) * deltaBytes
		dst = append(dst, `{"content":`...)
		dst = codec.AppendString(dst, s.reply.Text[from:min(from+deltaBytes, len(s.reply.Text))])
		dst = append(dst, '}')
	case k == s.finish():
		dst = append(dst, `{}`...)
		reason = `"` + s.finishReason() + `"`
	case k == s.deltas+1:
		call := s.toolCall("")
		dst = appendCall(dst, callDelta{ID: call.ID, Type: call.Type, Function: call.Function})
	default:
		dst = appendCall(dst, callDelta{Function: argumentsDelta{s.reply.Arguments}})
	}
	dst = append(dst, `,"finish_reason":`...)
	dst = append(dst, reason...)
	dst = append(dst, "}]"...)
	if s.reply.StreamUsage {
		dst = append(dst, `,"usage":null`...)
	}
	return append(dst, "}\n\n"...)
}

func (s stream) appendHead(dst []byte) []byte {
	dst = append(dst, `data: {"id":`...)
	dst = codec.AppendString(dst, completionID+s.reply.ResponseID)
	dst = append(dst, `,"object":"chat.completion.chunk","created":0,"model":`...)
	dst = codec.AppendString(dst, s.reply.Model)
	return append(dst, `,"choices":`...)
}

func appendCall(dst []byte, call callDelta) []byte {
	dst = append(dst, `{"tool_calls":[`...)
	dst = append(dst, codec.JSON(call)...)
	return append(dst, "]}"...)
}

func (s stream) finishReason() string {
	if s.tool {
		return "tool_calls"
	}
	return "stop"
}

func (s stream) toolCall(arguments string) toolCall {
	return toolCall{ID: s.reply.ResponseID + "-call", Type: "function",
		Function: function{Name: s.reply.ToolName, Arguments: arguments}}
}

func (Codec) Message(r codec.Reply) []byte {
	s := newStream(r)
	answer := assistant{Role: "assistant", Content: r.Text}
	if s.tool {
		answer.ToolCalls = []toolCall{s.toolCall(r.Arguments)}
	}
	return codec.JSON(completion{ID: completionID + r.ResponseID, Object: "chat.completion", Model: r.Model,
		Choices: []choice{{Message: answer, FinishReason: s.finishReason()}}, Usage: totalUsage})
}

func (Codec) Models(id string) []byte { return codec.OpenAIModels(id) }

var totalUsage = usage{Prompt: inputTokens, Completion: outputTokens, Total: inputTokens + outputTokens}

type completion struct {
	ID      string   `json:"id"`
	Object  string   `json:"object"`
	Created int      `json:"created"`
	Model   string   `json:"model"`
	Choices []choice `json:"choices"`
	Usage   usage    `json:"usage"`
}

type choice struct {
	Index        int       `json:"index"`
	Message      assistant `json:"message"`
	FinishReason string    `json:"finish_reason"`
}

type assistant struct {
	Role      string     `json:"role"`
	Content   string     `json:"content"`
	ToolCalls []toolCall `json:"tool_calls,omitempty"`
}

type toolCall struct {
	ID       string   `json:"id"`
	Type     string   `json:"type"`
	Function function `json:"function"`
}

type function struct {
	Name      string `json:"name"`
	Arguments string `json:"arguments"`
}

type callDelta struct {
	Index    int    `json:"index"`
	ID       string `json:"id,omitempty"`
	Type     string `json:"type,omitempty"`
	Function any    `json:"function"`
}

type argumentsDelta struct {
	Arguments string `json:"arguments"`
}

type usage struct {
	Prompt     int `json:"prompt_tokens"`
	Completion int `json:"completion_tokens"`
	Total      int `json:"total_tokens"`
}
