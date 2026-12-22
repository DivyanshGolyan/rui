package core

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"unicode"
)

type Aux struct {
	Name        string
	Match       AuxMatch
	ReplyText   string
	MaxPerAgent int
}

type AuxMatch struct {
	Path           string `json:"path"`
	NoTools        bool   `json:"no_tools"`
	SystemContains string `json:"system_contains"`
	Model          string `json:"model"`
}

type AuxRequest struct {
	Path, Model string
	Tools       int
	Object      bool
	System      func() string
}

type auxFile struct {
	Name        string          `json:"name"`
	Match       json.RawMessage `json:"match"`
	ReplyText   string          `json:"reply_text"`
	MaxPerAgent int             `json:"max_per_agent"`
}

func parseAux(raws []json.RawMessage, route string) ([]Aux, error) {
	var out []Aux
	names := map[string]bool{}
	for i, raw := range raws {
		var f auxFile
		if err := decodeObject(raw, &f, "name", "match", "max_per_agent"); err != nil {
			return nil, fmt.Errorf("aux %d: %w", i, err)
		}
		a := Aux{Name: f.Name, ReplyText: f.ReplyText, MaxPerAgent: f.MaxPerAgent}
		if err := decodeObject(f.Match, &a.Match, "path"); err != nil {
			return nil, fmt.Errorf("aux %d match: %w", i, err)
		}
		var err error
		switch {
		case a.Name == "" || names[a.Name]:
			err = errors.New("name is empty or used twice")
		case !strings.HasPrefix(a.Match.Path, "/"):
			err = errors.New("match path must start with /")
		case a.Match.Path == route && a.Match == AuxMatch{Path: route}:
			err = errors.New("a match on the route needs no_tools, system_contains or model")
		case a.MaxPerAgent < 1:
			err = errors.New("max_per_agent must be at least 1")
		case strings.ContainsFunc(a.ReplyText, func(r rune) bool { return r > unicode.MaxASCII }):
			err = errors.New("reply_text must be ASCII")
		}
		if err != nil {
			return nil, fmt.Errorf("aux %d: %w", i, err)
		}
		names[a.Name] = true
		out = append(out, a)
	}
	return out, nil
}

func (p *Profile) MatchAux(r AuxRequest) *Aux {
	for i := range p.Aux {
		if p.Aux[i].Match.holds(r) {
			return &p.Aux[i]
		}
	}
	return nil
}

func (m AuxMatch) holds(r AuxRequest) bool {
	if m.Path != r.Path {
		return false
	}
	if (m.NoTools || m.Model != "" || m.SystemContains != "") && !r.Object {
		return false
	}
	return (!m.NoTools || r.Tools == 0) &&
		(m.Model == "" || m.Model == r.Model) &&
		(m.SystemContains == "" || strings.Contains(r.System(), m.SystemContains))
}
