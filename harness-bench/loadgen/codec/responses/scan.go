package responses

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
)

type item struct {
	Type    string          `json:"type"`
	Role    string          `json:"role"`
	Content json.RawMessage `json:"content"`
	CallID  string          `json:"call_id"`
	Output  json.RawMessage `json:"output"`
}

type requestScan struct {
	req      codec.Request
	sawInput bool
	sawUser  bool
}

func (Codec) Scan(body io.Reader) (codec.Request, error) {
	var s requestScan
	n, err := codec.ReadObject(body, s.field)
	s.req.Bytes, s.req.Object = n, err == nil
	switch {
	case err != nil:
	case !s.sawInput:
		err = errors.New("request body has no input array")
	case !s.sawUser:
		err = errors.New("request has no user item")
	}
	return s.req, err
}

func (s *requestScan) field(key string, dec *json.Decoder) error {
	switch key {
	case "input":
		if s.sawInput {
			return errors.New("request body has two input arrays")
		}
		s.sawInput = true
		return s.input(dec)
	case "model":
		return codec.Field(dec, key, &s.req.Model)
	case "stream":
		return codec.Field(dec, key, &s.req.Stream)
	case "tools":
		var tools []json.RawMessage
		err := codec.Field(dec, key, &tools)
		s.req.Tools = len(tools)
		return err
	case "instructions":
		var raw json.RawMessage
		err := codec.Field(dec, key, &raw)
		s.req.System = append(s.req.System, raw)
		return err
	}
	return codec.Skip(dec)
}

func (s *requestScan) input(dec *json.Decoder) error {
	tok, err := dec.Token()
	if err != nil {
		return fmt.Errorf("input: %w", err)
	}
	if tok != json.Delim('[') {
		return errors.New("input is not an array")
	}
	for i := 0; dec.More(); i++ {
		var it item
		if err := dec.Decode(&it); err != nil {
			return fmt.Errorf("input item %d: %w", i, err)
		}
		if err := s.add(it); err != nil {
			return fmt.Errorf("input item %d: %w", i, err)
		}
	}
	return codec.Delim(dec, ']')
}

func (s *requestScan) add(it item) error {
	switch {
	case it.Role == "user":
		texts, err := codec.Texts(it.Content)
		if err != nil {
			return fmt.Errorf("user content: %w", err)
		}
		if len(texts) == 0 {
			texts = []string{""}
		}
		for _, text := range texts {
			s.req.Parts = append(s.req.Parts, core.Part{Text: text})
		}
		s.sawUser = true
	case it.Role == "system" || it.Role == "developer":
		s.req.System = append(s.req.System, it.Content)
	case it.Type == "function_call_output":
		output, err := outputString(it.Output)
		if err != nil {
			return err
		}
		s.req.Parts = append(s.req.Parts, core.Part{Result: &core.Result{CallID: it.CallID, Output: output}})
	}
	return nil
}

func outputString(raw json.RawMessage) (string, error) {
	if len(raw) == 0 || raw[0] != '"' {
		return string(raw), nil
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return "", fmt.Errorf("function_call_output output: %w", err)
	}
	return s, nil
}
