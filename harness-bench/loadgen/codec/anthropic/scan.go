package anthropic

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"

	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
)

type requestScan struct {
	req         codec.Request
	sawMessages bool
	sawText     bool
}

func (Codec) Scan(body io.Reader) (codec.Request, error) {
	var s requestScan
	n, err := codec.ReadObject(body, s.field)
	s.req.Bytes, s.req.Object = n, err == nil
	switch {
	case err != nil:
	case !s.sawMessages:
		err = errors.New("request body has no messages array")
	case !s.sawText:
		err = errors.New("request has no user text")
	}
	return s.req, err
}

func (s *requestScan) field(key string, dec *json.Decoder) error {
	switch key {
	case "messages":
		if s.sawMessages {
			return errors.New("request body has two messages arrays")
		}
		s.sawMessages = true
		return s.messages(dec)
	case "model":
		return codec.Field(dec, key, &s.req.Model)
	case "stream":
		return codec.Field(dec, key, &s.req.Stream)
	case "tools":
		var tools []json.RawMessage
		err := codec.Field(dec, key, &tools)
		s.req.Tools = len(tools)
		return err
	case "system":
		var raw json.RawMessage
		err := codec.Field(dec, key, &raw)
		s.req.System = append(s.req.System, raw)
		return err
	}
	return codec.Skip(dec)
}

func (s *requestScan) messages(dec *json.Decoder) error {
	if err := codec.Delim(dec, '['); err != nil {
		return fmt.Errorf("messages is not an array: %w", err)
	}
	for i := 0; dec.More(); i++ {
		var m struct {
			Role    string          `json:"role"`
			Content json.RawMessage `json:"content"`
		}
		if err := dec.Decode(&m); err != nil {
			return fmt.Errorf("message %d: %w", i, err)
		}
		switch m.Role {
		case "system":
			s.req.System = append(s.req.System, m.Content)
		case "user":
			if err := s.user(m.Content); err != nil {
				return fmt.Errorf("message %d: %w", i, err)
			}
		}
	}
	return codec.Delim(dec, ']')
}

func (s *requestScan) user(content json.RawMessage) error {
	blocks, err := codec.Blocks(content)
	if err != nil {
		return fmt.Errorf("user content: %w", err)
	}
	for _, b := range blocks {
		switch b.Type {
		case "text":
			s.req.Parts = append(s.req.Parts, core.Part{Text: b.Text})
			s.sawText = true
		case "tool_result":
			texts, err := codec.Texts(b.Content)
			if err != nil {
				return fmt.Errorf("tool_result content: %w", err)
			}
			s.req.Parts = append(s.req.Parts, core.Part{Result: &core.Result{
				CallID: callID(b.ToolUseID), Output: strings.Join(texts, "")}})
		}
	}
	return nil
}

func callID(toolUseID string) string {
	const suffix = "-call"
	if id, ok := strings.CutPrefix(toolUseID, toolID); ok {
		return id + suffix
	}
	if strings.HasSuffix(toolUseID, suffix) {
		return ""
	}
	return toolUseID
}
