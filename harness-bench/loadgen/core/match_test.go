package core

import (
	"reflect"
	"testing"
)

func TestMatch(t *testing.T) {
	const prompt = "Turn 1 of agent 0: go\nmore text "
	m := &Machine{owed: map[string]int{firstLine(prompt): 0}, agents: []agent{{prompt: prompt}}}
	text := func(s string) Part { return Part{Text: s} }
	result := func(id string) Part { return Part{Result: &Result{CallID: id}} }
	old := []Part{text("Turn 0 of agent 0: go"), result("old")}
	cases := []struct {
		name  string
		parts []Part
		want  string
		ids   []string
	}{
		{"exact", append(old, text(prompt)), prompt, nil},
		{"reminders in their own blocks", append(old, text("<system-reminder>a</system-reminder>"), text(prompt),
			result("c1"), text("<system-reminder>b</system-reminder>")), prompt, []string{"c1"}},
		{"reminder around it in one block", []Part{text("<system-reminder>\nx\n</system-reminder>\n" + prompt + "\ntail"), result("c1")}, prompt, []string{"c1"}},
		{"trailing space trimmed", []Part{text("Turn 1 of agent 0: go\nmore text")}, prompt, nil},
		{"quoted again after a result", []Part{text(prompt), result("c1"), text("reminder:\n" + prompt), result("c2")}, prompt, []string{"c1", "c2"}},
		{"not at a line start", []Part{text("say " + prompt)}, "say " + prompt, nil},
		{"only the first line", []Part{text("Turn 1 of agent 0: go")}, "Turn 1 of agent 0: go", nil},
		{"no user text", []Part{result("c1")}, "", []string{"c1"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ev := m.Match(tc.parts, 9)
			var ids []string
			for _, r := range ev.Results {
				ids = append(ids, r.CallID)
			}
			if ev.UserText != tc.want || ev.Bytes != 9 || !reflect.DeepEqual(ids, tc.ids) {
				t.Errorf("Match = %q %v, want %q %v", ev.UserText, ids, tc.want, tc.ids)
			}
		})
	}
}
