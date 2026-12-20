package responses

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

type Evidence struct {
	UserText string
	Results  []Result
	Bytes    int
}

type Result struct {
	CallID string
	Output string
}

func Scan(body io.Reader) (Evidence, error) {
	counted := &countingReader{r: body}
	s := requestScan{dec: json.NewDecoder(counted)}
	if err := s.object(); err != nil {
		return Evidence{}, err
	}
	if _, err := io.Copy(io.Discard, counted); err != nil {
		return Evidence{}, fmt.Errorf("read request body: %w", err)
	}
	s.ev.Bytes = int(counted.n)
	return s.ev, nil
}

type item struct {
	Type    string          `json:"type"`
	Role    string          `json:"role"`
	Content json.RawMessage `json:"content"`
	CallID  string          `json:"call_id"`
	Output  json.RawMessage `json:"output"`
}

type part struct {
	Type string `json:"type"`
	Text string `json:"text"`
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

type requestScan struct {
	dec      *json.Decoder
	ev       Evidence
	sawInput bool
	sawUser  bool
}

func (s *requestScan) object() error {
	if err := s.delim('{'); err != nil {
		return fmt.Errorf("request body is not a JSON object: %w", err)
	}
	for s.dec.More() {
		key, err := s.dec.Token()
		if err != nil {
			return fmt.Errorf("request body: %w", err)
		}
		if key != "input" {
			var skipped json.RawMessage
			if err := s.dec.Decode(&skipped); err != nil {
				return fmt.Errorf("request body: %w", err)
			}
			continue
		}
		if s.sawInput {
			return errors.New("request body has two input arrays")
		}
		s.sawInput = true
		if err := s.input(); err != nil {
			return err
		}
	}
	if err := s.delim('}'); err != nil {
		return fmt.Errorf("request body: %w", err)
	}
	if !s.sawInput {
		return errors.New("request body has no input array")
	}
	if !s.sawUser {
		return errors.New("request has no user item")
	}
	return nil
}

func (s *requestScan) input() error {
	tok, err := s.dec.Token()
	if err != nil {
		return fmt.Errorf("input: %w", err)
	}
	if tok != json.Delim('[') {
		return errors.New("input is not an array")
	}
	for i := 0; s.dec.More(); i++ {
		var it item
		if err := s.dec.Decode(&it); err != nil {
			return fmt.Errorf("input item %d: %w", i, err)
		}
		if err := s.add(it); err != nil {
			return fmt.Errorf("input item %d: %w", i, err)
		}
	}
	return s.delim(']')
}

func (s *requestScan) add(it item) error {
	switch {
	case it.Role == "user":
		text, err := firstInputText(it.Content)
		if err != nil {
			return err
		}
		s.ev.UserText = text
		s.ev.Results = nil
		s.sawUser = true
	case it.Type == "function_call_output":
		output, err := outputString(it.Output)
		if err != nil {
			return err
		}
		s.ev.Results = append(s.ev.Results, Result{CallID: it.CallID, Output: output})
	}
	return nil
}

func (s *requestScan) delim(want json.Delim) error {
	tok, err := s.dec.Token()
	if err != nil {
		return err
	}
	if tok != want {
		return fmt.Errorf("expected %q, found %v", want, tok)
	}
	return nil
}

func firstInputText(content json.RawMessage) (string, error) {
	var parts []part
	if err := json.Unmarshal(content, &parts); err != nil {
		return "", fmt.Errorf("user content: %w", err)
	}
	for _, p := range parts {
		if p.Type == "input_text" {
			return p.Text, nil
		}
	}
	return "", nil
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
