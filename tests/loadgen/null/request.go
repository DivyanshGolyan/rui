package null

import (
	"encoding/json"
	"strings"
)

// bashOutput is the output every tool call of the fake agent returns.
const bashOutput = "Bash succeeded. Exit code: 0.\nstdout:\n"

// modelName is the model field of every request; the fake model ignores it.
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

// functionCallItem echoes a tool call the model made earlier in the turn.
type functionCallItem struct {
	Type string `json:"type"`
	call
}

type functionOutputItem struct {
	Type   string `json:"type"`
	CallID string `json:"call_id"`
	Output string `json:"output"`
}

// buildRequest returns the Responses request for one request of a turn: the preamble, the user
// text, then each earlier call with its output. skipResult gives the last output the wrong call id.
func buildRequest(preamble, text string, calls []call, skipResult bool) ([]byte, error) {
	input := []any{
		message{Role: "developer", Content: []inputText{{Type: "input_text", Text: preamble}}},
		message{Role: "user", Content: []inputText{{Type: "input_text", Text: text}}},
	}
	for i, c := range calls {
		input = append(input, functionCallItem{Type: "function_call", call: c})
		callID := c.CallID
		if skipResult && i == len(calls)-1 {
			callID = "wrong"
		}
		input = append(input, functionOutputItem{Type: "function_call_output", CallID: callID, Output: bashOutput})
	}
	return json.Marshal(requestBody{Model: modelName, Stream: true, Input: input})
}

// fillerText returns n bytes of developer text.
func fillerText(n int) string {
	return strings.Repeat(fillerLine, n/len(fillerLine)+1)[:n]
}
