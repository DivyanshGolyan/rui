package null

import (
	"encoding/json"
	"strings"
)

const bashOutput = "Bash succeeded. Exit code: 0.\nstdout:\n"

const modelName = "null"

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

const requestHead = `{"model":"` + modelName + `","stream":true,"input":[`

type transcript struct {
	encoded    []byte
	lastStart  int
	lastResult *functionOutputItem
}

func (t *transcript) add(item any) error {
	encoded, err := json.Marshal(item)
	if err != nil {
		return err
	}
	t.lastResult = nil
	if out, ok := item.(functionOutputItem); ok {
		t.lastResult = &out
	}
	if len(t.encoded) > 0 {
		t.encoded = append(t.encoded, ',')
	}
	t.lastStart = len(t.encoded)
	t.encoded = append(t.encoded, encoded...)
	return nil
}

func (t *transcript) request(skipResult bool) ([]byte, error) {
	kept, tail := t.encoded, []byte(nil)
	if skipResult && t.lastResult != nil {
		wrong := *t.lastResult
		wrong.CallID = "wrong"
		encoded, err := json.Marshal(wrong)
		if err != nil {
			return nil, err
		}
		kept, tail = t.encoded[:t.lastStart], encoded
	}
	body := make([]byte, 0, len(requestHead)+len(kept)+len(tail)+2)
	body = append(append(append(body, requestHead...), kept...), tail...)
	return append(body, ']', '}'), nil
}

func outputFor(token string, size int) string {
	out := bashOutput
	if token != "" {
		out += token + "\n"
	}
	return out + strings.Repeat("0", size)
}

func fillerText(n int) string {
	return strings.Repeat(fillerLine, n/len(fillerLine)+1)[:n]
}
