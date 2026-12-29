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
		key, rest, more := cutPromptLine(text)
		if i, ok := m.owed[key]; ok {
			if prompt := m.agents[i].prompt; strings.HasPrefix(text, trimPrompt(prompt)) {
				return prompt, true
			}
		}
		if !more {
			return "", false
		}
		text = rest
	}
}

type promptKey string

func firstLine(text string) promptKey {
	key, _, _ := cutPromptLine(text)
	return key
}

func cutPromptLine(text string) (promptKey, string, bool) {
	line, rest, more := strings.Cut(text, "\n")
	return promptKey(trimPrompt(line)), rest, more
}

func trimPrompt(text string) string {
	return strings.TrimRight(text, " \n")
}
