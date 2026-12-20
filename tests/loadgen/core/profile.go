package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
)

// Tool is the tool call a harness sends for one action kind. Arguments is the
// template for the call's arguments; ${key} is replaced by the action's key.
// ResultContains is the text that proves a tool result (empty: unproven).
type Tool struct {
	Name, Arguments, ResultContains string
}

// Profile is a harness profile file (contract section 2).
type Profile struct {
	Name, Wire, Route, Users string
	TLS, HTTP2               bool
	MaxStreams               int
	Tools                    map[string]Tool
	Digest                   string
}

type profileFile struct {
	Version   int                        `json:"version"`
	Name      string                     `json:"name"`
	Wire      string                     `json:"wire"`
	Transport json.RawMessage            `json:"transport"`
	Route     string                     `json:"route"`
	Tools     map[string]json.RawMessage `json:"tools"`
	Aux       []json.RawMessage          `json:"aux"`
	Users     string                     `json:"users"`
}

type transportFile struct {
	TLS        bool `json:"tls"`
	HTTP2      bool `json:"http2"`
	MaxStreams int  `json:"max_streams"`
}

type toolFile struct {
	Name           string  `json:"name"`
	Arguments      string  `json:"arguments"`
	ResultContains *string `json:"result_contains"`
}

var profileKeys = []string{"version", "name", "wire", "transport", "route", "tools", "aux", "users"}

// LoadProfile reads and validates the harness profile at path. Digest is the
// SHA-256 hex of the file's bytes.
func LoadProfile(path string) (*Profile, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	p, err := parseProfile(data)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	sum := sha256.Sum256(data)
	p.Digest = hex.EncodeToString(sum[:])
	return p, nil
}

func parseProfile(data []byte) (*Profile, error) {
	var f profileFile
	if err := decodeObject(data, &f, profileKeys...); err != nil {
		return nil, err
	}
	switch {
	case f.Version != 1:
		return nil, fmt.Errorf("version %d is not 1", f.Version)
	case f.Name == "":
		return nil, errors.New("name is empty")
	case f.Wire != "openai-responses":
		return nil, fmt.Errorf("wire %q is not openai-responses", f.Wire)
	case f.Route == "":
		return nil, errors.New("route is empty")
	case len(f.Aux) > 0:
		return nil, errors.New("aux calls are not supported in version 1")
	case f.Users != "rui" && f.Users != "line":
		return nil, fmt.Errorf("users %q is not rui or line", f.Users)
	case f.Tools == nil:
		return nil, errors.New("tools is not an object")
	}
	var tr transportFile
	if err := decodeObject(f.Transport, &tr, "tls", "http2", "max_streams"); err != nil {
		return nil, fmt.Errorf("transport: %w", err)
	}
	if tr.MaxStreams < 1 {
		return nil, errors.New("transport max_streams must be at least 1")
	}
	p := &Profile{
		Name: f.Name, Wire: f.Wire, Route: f.Route, Users: f.Users,
		TLS: tr.TLS, HTTP2: tr.HTTP2, MaxStreams: tr.MaxStreams,
		Tools: map[string]Tool{},
	}
	for kind, raw := range f.Tools {
		t, err := parseTool(raw)
		if err != nil {
			return nil, fmt.Errorf("tools %s: %w", kind, err)
		}
		p.Tools[kind] = t
	}
	return p, nil
}

func parseTool(raw json.RawMessage) (Tool, error) {
	var f toolFile
	if err := decodeObject(raw, &f, "name", "arguments"); err != nil {
		return Tool{}, err
	}
	if f.Name == "" {
		return Tool{}, errors.New("name is empty")
	}
	noValue := func(string) (string, error) { return "", nil }
	if _, err := expand(f.Arguments, noValue); err != nil {
		return Tool{}, err
	}
	t := Tool{Name: f.Name, Arguments: f.Arguments}
	if f.ResultContains != nil {
		if *f.ResultContains == "" {
			return Tool{}, errors.New("result_contains is empty")
		}
		t.ResultContains = *f.ResultContains
	}
	return t, nil
}

// Render returns the tool call's arguments for action a.
func (t Tool) Render(a *Action) (string, error) {
	if a == nil {
		return "", errors.New("no action to render")
	}
	return expand(t.Arguments, func(key string) (string, error) {
		raw, err := actionValue(a, key)
		if err != nil {
			return "", err
		}
		return canonicalJSON(raw)
	})
}

// check reports a ${key} of the template that action a lacks.
func (t Tool) check(a *Action) error {
	_, err := expand(t.Arguments, func(key string) (string, error) {
		_, err := actionValue(a, key)
		return "", err
	})
	return err
}

func actionValue(a *Action, key string) (json.RawMessage, error) {
	raw, ok := a.Fields[key]
	if !ok || string(raw) == "null" {
		return nil, fmt.Errorf("action has no key %q", key)
	}
	return raw, nil
}

// expand replaces each ${key} in template by lookup(key).
func expand(template string, lookup func(key string) (string, error)) (string, error) {
	var out strings.Builder
	for {
		i := strings.Index(template, "${")
		if i < 0 {
			out.WriteString(template)
			return out.String(), nil
		}
		out.WriteString(template[:i])
		rest := template[i+2:]
		j := strings.IndexByte(rest, '}')
		if j < 0 {
			return "", errors.New("unclosed ${ in arguments")
		}
		key := rest[:j]
		if !validKey(key) {
			return "", fmt.Errorf("${%s} is not a key name", key)
		}
		v, err := lookup(key)
		if err != nil {
			return "", err
		}
		out.WriteString(v)
		template = rest[j+1:]
	}
}

func validKey(key string) bool {
	if key == "" {
		return false
	}
	for _, c := range key {
		if c != '_' && !('a' <= c && c <= 'z') && !('A' <= c && c <= 'Z') && !('0' <= c && c <= '9') {
			return false
		}
	}
	return true
}

// canonicalJSON encodes raw compactly, without HTML escaping, so that a string
// argument keeps its quotes, ampersands and angle brackets as written.
func canonicalJSON(raw json.RawMessage) (string, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		return "", err
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return "", err
	}
	return strings.TrimSuffix(buf.String(), "\n"), nil
}
