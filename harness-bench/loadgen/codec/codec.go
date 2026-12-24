package codec

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"

	"harnessbench/loadgen/core"
)

type Request struct {
	Model       string
	Tools       int
	Stream      bool
	Object      bool
	StreamUsage bool
	System      []json.RawMessage
	Parts       []core.Part
	Bytes       int
}

func (r Request) Latest() core.Evidence {
	ev := core.Evidence{Bytes: r.Bytes}
	for _, p := range r.Parts {
		if p.Result == nil {
			ev.UserText, ev.Results = p.Text, nil
			continue
		}
		ev.Results = append(ev.Results, *p.Result)
	}
	return ev
}

func (r Request) SystemText() string {
	var out strings.Builder
	for _, raw := range r.System {
		texts, err := Texts(raw)
		if err != nil {
			continue
		}
		for _, t := range texts {
			out.WriteString(t)
			out.WriteByte('\n')
		}
	}
	return out.String()
}

type Reply struct {
	ResponseID  string
	Model       string
	Text        string
	ToolName    string
	Arguments   string
	StreamUsage bool
}

type Stream interface {
	Len() int
	End() int
	Pace(k int) (at, of int)
	ArgsIndex() int
	Append(dst []byte, k int) []byte
}

type Codec interface {
	Scan(body io.Reader) (Request, error)
	Header(responseID string) [][2]string
	Stream(Reply) Stream
	Message(Reply) []byte
	Models(id string) []byte
}

type Block struct {
	Type      string          `json:"type"`
	Text      string          `json:"text"`
	ToolUseID string          `json:"tool_use_id"`
	Content   json.RawMessage `json:"content"`
}

func Blocks(content json.RawMessage) ([]Block, error) {
	switch {
	case len(content) == 0 || string(content) == "null":
		return nil, nil
	case content[0] == '"':
		var s string
		err := json.Unmarshal(content, &s)
		return []Block{{Type: "text", Text: s}}, err
	}
	var blocks []Block
	err := json.Unmarshal(content, &blocks)
	return blocks, err
}

func Texts(content json.RawMessage) ([]string, error) {
	blocks, err := Blocks(content)
	var texts []string
	for _, b := range blocks {
		if b.Type == "text" || b.Type == "input_text" {
			texts = append(texts, b.Text)
		}
	}
	return texts, err
}

type countingReader struct {
	r io.Reader
	n int64
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += int64(n)
	return n, err
}

func ReadObject(body io.Reader, field func(key string, dec *json.Decoder) error) (int, error) {
	counted := &countingReader{r: body}
	dec := json.NewDecoder(counted)
	dec.UseNumber()
	err := object(dec, field)
	if _, derr := io.Copy(io.Discard, counted); derr != nil && err == nil {
		err = fmt.Errorf("read request body: %w", derr)
	}
	if err != nil {
		var syntax *json.SyntaxError
		if errors.As(err, &syntax) {
			err = fmt.Errorf("request body is not a JSON object: invalid syntax at byte %d", syntax.Offset)
		}
	}
	return int(counted.n), err
}

func object(dec *json.Decoder, field func(key string, dec *json.Decoder) error) error {
	if err := Delim(dec, '{'); err != nil {
		return fmt.Errorf("request body is not a JSON object: %w", err)
	}
	for dec.More() {
		tok, err := dec.Token()
		if err != nil {
			return fmt.Errorf("request body: %w", err)
		}
		key, ok := tok.(string)
		if !ok {
			return errors.New("request body: key is not a string")
		}
		if err := field(key, dec); err != nil {
			return err
		}
	}
	if err := Delim(dec, '}'); err != nil {
		return fmt.Errorf("request body: %w", err)
	}
	return nil
}

func Delim(dec *json.Decoder, want json.Delim) error {
	tok, err := dec.Token()
	if err != nil {
		return err
	}
	if tok != want {
		return fmt.Errorf("expected %q, found %T", want, tok)
	}
	return nil
}

func Field(dec *json.Decoder, key string, v any) error {
	if err := dec.Decode(v); err != nil {
		return fmt.Errorf("request body %s: %w", key, err)
	}
	return nil
}

func Skip(dec *json.Decoder) error {
	var skipped json.RawMessage
	if err := dec.Decode(&skipped); err != nil {
		return fmt.Errorf("request body: %w", err)
	}
	return nil
}

func OpenAIModels(id string) []byte {
	return JSON(map[string]any{"object": "list",
		"data": []any{map[string]any{"id": id, "object": "model", "created": 0, "owned_by": "bench"}}})
}
