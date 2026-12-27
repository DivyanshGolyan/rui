package core

import (
	"reflect"
	"testing"
)

func TestMatch(t *testing.T) {
	const prompt = "Turn 1 of agent 0: go\nmore text "
	const short = "Turn 1  "
	m := NewMachine(fixedPlan(
		[]Step{row(0, 0, 0, 0, prompt, nil)},
		[]Step{row(1, 0, 0, 0, short, nil)},
	), testProfile)
	m.Step(Start{Now: 1})
	m.Step(Due{Agent: 0, Now: 1})
	m.Step(Due{Agent: 1, Now: 1})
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
		{"single line trimmed", []Part{text("Turn 1")}, short, nil},
		{"space before a reminder", []Part{text(short + "\nreminder")}, short, nil},
		{"trimmed then quoted", append(old, text("Turn 1"), result("c1"), text(short), result("c2")), short, []string{"c1", "c2"}},
		{"longer first line", []Part{text("Turn 11")}, "Turn 11", nil},
		{"leading space", []Part{text(" Turn 1")}, " Turn 1", nil},
		{"trailing tab", []Part{text("Turn 1\t")}, "Turn 1\t", nil},
		{"interior space", []Part{text("Turn 1 of agent 0: go \nmore text")}, "Turn 1 of agent 0: go \nmore text", nil},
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

func TestMatchOnlyWhilePromptIsOwed(t *testing.T) {
	rows := lines(row0, row1, edit(row2, `"p1"`, `"p1 \n \n"`))
	plan, err := LoadPlan(writePlanFiles(t, validHeader, rows))
	if err != nil {
		t.Fatal(err)
	}
	m := NewMachine(plan, testProfile)
	m.Step(Start{Now: 1})
	runScript(t, m, []stepCase{
		{"submit", Due{Agent: 1, Now: 1}, []Effect{Submit{Agent: 1, Text: "p1 \n \n", DueNs: 1}}},
		{"accepted", Accepted{Agent: 1, Now: 2}, nil},
	})
	parts := []Part{{Text: "reminder\np1"}, {Text: "tail  \n"}}
	runScript(t, m, []stepCase{
		{"trimmed", Request{Ev: m.Match(parts, 45), Now: 3}, []Effect{Reply{Agent: 1, ResponseID: "r1", Step: plan.Agents[1][0]}}},
		{"retire", Sent{ResponseID: "r1", Now: 4}, nil},
	})
	if got := m.Match(parts, 45); got.UserText != "tail  \n" || got.Bytes != 45 {
		t.Fatalf("after reply, Match = %+v, want the last text block and original byte count", got)
	}
}
