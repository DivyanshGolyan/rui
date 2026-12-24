package chat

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
	case "stream_options":
		var options struct {
			IncludeUsage bool `json:"include_usage"`
		}
		err := codec.Field(dec, key, &options)
		s.req.StreamUsage = options.IncludeUsage
		return err
	case "tools":
		var tools []json.RawMessage
		err := codec.Field(dec, key, &tools)
		s.req.Tools = len(tools)
		return err
	}
	return codec.Skip(dec)
}

func (s *requestScan) messages(dec *json.Decoder) error {
	if err := codec.Delim(dec, '['); err != nil {
		return fmt.Errorf("messages is not an array: %w", err)
	}
	for i := 0; dec.More(); i++ {
		var m message
		if err := dec.Decode(&m); err != nil {
			return fmt.Errorf("message %d: %w", i, err)
		}
		if err := s.add(m); err != nil {
			return fmt.Errorf("message %d: %w", i, err)
		}
	}
	return codec.Delim(dec, ']')
}

type message struct {
	Role       string          `json:"role"`
	Content    json.RawMessage `json:"content"`
	ToolCallID string          `json:"tool_call_id"`
}

func (s *requestScan) add(m message) error {
	switch m.Role {
	case "system", "developer":
		s.req.System = append(s.req.System, m.Content)
	case "user":
		texts, err := codec.Texts(m.Content)
		if err != nil {
			return fmt.Errorf("user content: %w", err)
		}
		for _, text := range texts {
			s.req.Parts = append(s.req.Parts, core.Part{Text: text})
			s.sawText = true
		}
	case "tool":
		texts, err := codec.Texts(m.Content)
		if err != nil {
			return fmt.Errorf("tool content: %w", err)
		}
		s.req.Parts = append(s.req.Parts, core.Part{Result: &core.Result{
			CallID: m.ToolCallID, Output: strings.Join(texts, "")}})
	}
	return nil
}
