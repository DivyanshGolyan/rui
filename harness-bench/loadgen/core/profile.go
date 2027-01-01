package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"strings"
)

type Tool struct {
	Name, Arguments, ResultContains string
}

type Profile struct {
	Name, Wire, Users string
	Route             url.URL
	TLS, HTTP2        bool
	MaxStreams        int
	Tools             map[string]Tool
	Aux               []Aux
	Digest            string
}

type profileFile struct {
	Version   int                        `json:"version"`
	Name      string                     `json:"name"`
	Wire      string                     `json:"wire"`
	Transport json.RawMessage            `json:"transport"`
	Route     *string                    `json:"route"`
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

var defaultRoutes = map[string]string{
	"openai-responses":   "/responses",
	"anthropic-messages": "/v1/messages",
	"openai-chat":        "/chat/completions",
}

var profileKeys = []string{"version", "name", "wire", "transport", "tools", "aux", "users"}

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
	rawRoute := defaultRoutes[f.Wire]
	switch {
	case f.Version != 1:
		return nil, fmt.Errorf("version %d is not 1", f.Version)
	case f.Name == "":
		return nil, errors.New("name is empty")
	case rawRoute == "":
		return nil, fmt.Errorf("wire %q is not openai-responses, anthropic-messages or openai-chat", f.Wire)
	case f.Route != nil && *f.Route == "":
		return nil, errors.New("route is empty")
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
	if tr.HTTP2 && !tr.TLS {
		return nil, errors.New("transport http2 needs tls")
	}
	if f.Route != nil {
		rawRoute = *f.Route
	}
	route, err := url.ParseRequestURI(rawRoute)
	if err != nil || !strings.HasPrefix(rawRoute, "/") {
		return nil, errors.New("route must be an absolute path with an optional query")
	}
	aux, err := parseAux(f.Aux, route.Path)
	if err != nil {
		return nil, err
	}
	p := &Profile{
		Name: f.Name, Wire: f.Wire, Route: *route, Users: f.Users,
		TLS: tr.TLS, HTTP2: tr.HTTP2, MaxStreams: tr.MaxStreams,
		Tools: map[string]Tool{}, Aux: aux,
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
	noValue := func(string, bool) (string, error) { return "", nil }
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

func (t Tool) Render(a *Action, shellID string) (string, error) {
	if a == nil {
		return "", errors.New("no action to render")
	}
	return expand(t.Arguments, func(key string, raw bool) (string, error) {
		if key == "shell_id" {
			if shellID == "" {
				return "", errors.New("shell has not opened")
			}
			encoded, err := json.Marshal(shellID)
			return string(encoded), err
		}
		value, err := actionValue(a, key)
		if err != nil {
			return "", err
		}
		if raw {
			return unquotedJSON(key, value)
		}
		return canonicalJSON(value)
	})
}

func (t Tool) check(a *Action) (needsShell bool, err error) {
	_, err = expand(t.Arguments, func(key string, raw bool) (string, error) {
		if key == "shell_id" {
			if raw {
				return "", errors.New("shell_id requires a JSON string")
			}
			needsShell = true
			return "", nil
		}
		value, err := actionValue(a, key)
		if err == nil && raw {
			_, err = unquotedJSON(key, value)
		}
		return "", err
	})
	return needsShell, err
}

func actionValue(a *Action, key string) (json.RawMessage, error) {
	raw, ok := a.Fields[key]
	if !ok || string(raw) == "null" {
		return nil, fmt.Errorf("action has no key %q", key)
	}
	return raw, nil
}

func expand(template string, lookup func(key string, raw bool) (string, error)) (string, error) {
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
		key, raw := strings.CutSuffix(rest[:j], "|raw")
		if !validKey(key) {
			return "", fmt.Errorf("${%s} is not a key name", rest[:j])
		}
		v, err := lookup(key, raw)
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

func unquotedJSON(key string, raw json.RawMessage) (string, error) {
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return "", fmt.Errorf("${%s|raw} needs a string", key)
	}
	quoted, err := canonicalJSON(raw)
	if err != nil {
		return "", err
	}
	return quoted[1 : len(quoted)-1], nil
}
