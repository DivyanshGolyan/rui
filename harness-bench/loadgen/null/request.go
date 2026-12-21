package null

import (
	"encoding/json"
	"strings"
)

const bashOutput = "Bash succeeded. Exit code: 0.\nstdout:\n"

const modelName = "null"

type requestBody struct {
	Model  string `json:"model"`
	Stream bool   `json:"stream"`
	Input  []any  `json:"input"`
}

type message struct {
	Role    string      `json:"role"`
	Content []inputText `json:"content"`
}

type inputText struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

type functionOutputItem struct {
	Type   string `json:"type"`
	CallID string `json:"call_id"`
	Output string `json:"output"`
}

func buildRequest(preamble string, transcript []any, skipResult bool) ([]byte, error) {
	input := []any{message{Role: "developer", Content: []inputText{{Type: "input_text", Text: preamble}}}}
	input = append(input, transcript...)
	if n := len(input); skipResult {
		if out, ok := input[n-1].(functionOutputItem); ok {
			out.CallID = "wrong"
			input[n-1] = out
		}
	}
	return json.Marshal(requestBody{Model: modelName, Stream: true, Input: input})
}

func outputFor(size int) string {
	if size == 0 {
		return bashOutput
	}
	return bashOutput + fillerText(size)
}

func fillerText(n int) string {
	return strings.Repeat(fillerLine, n/len(fillerLine)+1)[:n]
}
