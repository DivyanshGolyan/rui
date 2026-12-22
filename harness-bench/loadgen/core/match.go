package core

import "strings"

type Part struct {
	Text   string
	Result *Result
}

func (m *Machine) Match(parts []Part, bytes int) Evidence {
	at, text := -1, ""
	for i, p := range parts {
		if p.Result != nil {
			continue
		}
		at, text = i, p.Text
		if prompt, ok := m.owedPrompt(p.Text); ok {
			text = prompt
			break
		}
	}
	ev := Evidence{UserText: text, Bytes: bytes}
	for _, p := range parts[at+1:] {
		if p.Result != nil {
			ev.Results = append(ev.Results, *p.Result)
		}
	}
	return ev
}

func (m *Machine) owedPrompt(text string) (string, bool) {
	for {
		line, rest, more := strings.Cut(text, "\n")
		if i, ok := m.owed[line]; ok {
			if prompt := m.agents[i].prompt; strings.HasPrefix(text, strings.TrimRight(prompt, " \n")) {
				return prompt, true
			}
		}
		if !more {
			return "", false
		}
		text = rest
	}
}

func firstLine(s string) string {
	line, _, _ := strings.Cut(s, "\n")
	return line
}
