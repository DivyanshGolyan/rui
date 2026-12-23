package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	timedTurns = 60
	settleNs   = 100 * ms
	minCalls   = 5
)

var (
	historyTurns = []int{2, 2, 1}
	v2Levels     = []int{1, 2, 3}
)

func v2Spec(turnTimeout time.Duration) planSpec {
	spec := planSpec{header: map[string]any{
		"version": 2, "profile": "null", "agents": len(historyTurns), "mode": "levels",
		"levels": v2Levels, "settle_ns": settleNs, "window_ns": 600 * ms, "min_calls": minCalls,
		"max_window_ns": 10000 * ms, "turn_timeout_ns": int64(turnTimeout), "drain_ns": 5000 * ms,
		"cutoff_reply_bytes": 128, "reply_line": replyLine,
		"trailer": "immediate", "history_turns_parallel": 2,
	}}
	for agent, history := range historyTurns {
		for turn := range history {
			row := step(0, fmt.Sprintf("History %d of agent %d.", turn, agent), 2048, nil)
			row["agent"], row["turn"], row["history"] = agent, turn, true
			spec.steps = append(spec.steps, row)
		}
		for i := range timedTurns {
			spec.steps = append(spec.steps, v2Turn(agent, history+i, i)...)
		}
	}
	return spec
}

func v2Turn(agent, turn, i int) []map[string]any {
	token := fmt.Sprintf("shell-%d-%d.", agent, i)
	actions := []map[string]any{
		{"kind": "shell", "description": "d", "proof": token, "sleep_ns": 20 * ms, "output_bytes": 64,
			"command": fmt.Sprintf(`sleep 0.02 && printf '%%s\n' %s; printf '%%064d' 0`, token)},
		{"kind": "read", "path": "notes.txt", "proof": fmt.Sprintf("read-%d-%d.", agent, i), "sleep_ns": 0, "output_bytes": 0},
		{"kind": "edit", "path": "notes.txt", "old": fmt.Sprintf("slot-%d;", i), "new": fmt.Sprintf("done-%d;", i),
			"sleep_ns": 0, "output_bytes": 0},
		nil,
	}
	var rows []map[string]any
	for call, action := range actions {
		row := step(call, fmt.Sprintf("Timed %d of agent %d.", i, agent), 256, action)
		row["agent"], row["turn"] = agent, turn
		if call == 0 && i == 0 {
			row["offset_ns"] = int64(agent) * ms
		}
		rows = append(rows, row)
	}
	return rows
}

func workDir(t *testing.T) string {
	t.Helper()
	work := t.TempDir()
	for agent := range historyTurns {
		var notes strings.Builder
		for i := range timedTurns {
			fmt.Fprintf(&notes, "read-%d-%d. slot-%d;\n", agent, i, i)
		}
		dir := filepath.Join(work, fmt.Sprintf("agent-%d", agent))
		if err := os.Mkdir(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "notes.txt"), []byte(notes.String()), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return work
}

type measuredLevel struct {
	msg  msg
	rows []windowRow
}

type windowRow struct {
	callRow
	NextReceivedNs int64  `json:"next_received_ns"`
	Owed           string `json:"owed"`
}

func expectLevel(t *testing.T, s *session, level, repeat int) measuredLevel {
	t.Helper()
	if repeat == 0 {
		opening := s.run.expect("level")
		if opening.num("level") != int64(level) || opening.num("agents") != int64(v2Levels[level]) {
			t.Errorf("level message %v", opening)
		}
	}
	measuring := s.run.expect("measuring")
	m := s.run.expect("measured")
	begin, end := m.num("begin_ns"), m.num("end_ns")
	if begin != measuring.num("begin_ns") || end-begin < 600*ms || m.num("level") != int64(level) ||
		m.num("agents") != int64(v2Levels[level]) {
		t.Errorf("measured %v after %v", m, measuring)
	}
	if want := fmt.Sprintf("levels/%d-%d.ndjson", level, repeat); m.str("rows") != want {
		t.Errorf("rows %q, want %q", m.str("rows"), want)
	}
	rows := readRows[windowRow](t, filepath.Join(s.out, m.str("rows")))
	checkWindow(t, m, rows)
	return measuredLevel{m, rows}
}

func checkWindow(t *testing.T, m msg, rows []windowRow) {
	t.Helper()
	begin, end, sent := m.num("begin_ns"), m.num("end_ns"), int64(0)
	messages := 0
	for _, r := range rows {
		if r.Kind != nil && *r.Kind == "message" {
			messages++
			if r.SentNs == 0 || r.SentNs >= end || r.NextReceivedNs >= end || (r.NextReceivedNs != 0 && r.NextReceivedNs < max(begin, r.SentNs)) {
				t.Errorf("message row outside its window: %+v", r)
			}
			continue
		}
		if r.ReceivedNs >= end || r.SentNs >= end || r.NextReceivedNs >= end {
			t.Errorf("row past end_ns: %+v", r)
		}
		if r.SentNs >= begin {
			sent++
		}
		owed := ""
		switch {
		case r.SentNs == 0:
			owed = "reply"
		case r.Kind != nil && r.NextReceivedNs == 0:
			owed = "request"
		}
		if r.Owed != owed {
			t.Errorf("row owes %q, want %q: %+v", r.Owed, owed, r)
		}
	}
	if messages == 0 {
		t.Errorf("no message rows in %v", m)
	}
	if m.num("calls") != sent || sent < minCalls {
		t.Errorf("measured %d calls, rows have %d sent in the window", m.num("calls"), sent)
	}
	if ideal := m.num("ideal_calls"); ideal < sent || sent*10 < ideal*7 {
		t.Errorf("%d calls, ideal %d", sent, ideal)
	}
	if health, ok := m["health"].(map[string]any); !ok || health["measured"] == nil || health["verdict"] == nil {
		t.Errorf("health %v", m["health"])
	}
}

func TestVersion2Case(t *testing.T) {
	skipUnlessE2E(t)
	work := workDir(t)
	s := goSession(t, writePlan(t, v2Spec(5*time.Second)), "", "--settle", "--work-dir", work)
	var levels []measuredLevel
	for level := range v2Levels {
		if level > 0 {
			s.run.send(map[string]any{"type": "next"})
		}
		levels = append(levels, expectLevel(t, s, level, 0))
	}
	s.run.send(map[string]any{"type": "repeat"})
	levels = append(levels, expectLevel(t, s, 2, 1))
	s.run.send(map[string]any{"type": "stop"})
	if fin := s.finishOK(t); fin.str("status") != "ok" {
		t.Errorf("finished status %q, want ok", fin.str("status"))
	}
	if r := readRunFile(t, s.out); len(r.Levels) != 4 || r.Levels[3]["rows"] != "levels/2-1.ndjson" {
		t.Errorf("run.json levels %v", r.Levels)
	}
	users := readRows[userRow](t, filepath.Join(s.out, "users.ndjson"))
	checkV2Users(t, users, levels)
	checkV2Calls(t, readRows[callRow](t, filepath.Join(s.out, "calls.ndjson")), work)
}

func checkV2Users(t *testing.T, users []userRow, levels []measuredLevel) {
	t.Helper()
	settled := map[[2]int]int64{}
	history := 0
	for _, u := range users {
		if u.History != (u.Turn < historyTurns[u.Agent]) {
			t.Errorf("agent %d turn %d: history %v", u.Agent, u.Turn, u.History)
		}
		if u.SettledNs == 0 || u.SettledNs < u.AcceptedNs {
			t.Errorf("agent %d turn %d: accepted_ns %d, settled_ns %d", u.Agent, u.Turn, u.AcceptedNs, u.SettledNs)
		}
		if u.History {
			history++
		}
		if u.Turn == historyTurns[u.Agent] {
			begin := levels[u.Agent].msg.num("begin_ns")
			if joined := u.DueNs - int64(u.Agent)*ms; begin != joined+settleNs || joined < settled[[2]int{u.Agent, u.Turn - 1}] {
				t.Errorf("agent %d first timed turn due %d, level measured from %d", u.Agent, u.DueNs, begin)
			}
		}
		if previous := settled[[2]int{u.Agent, u.Turn - 1}]; u.DueNs < previous {
			t.Errorf("agent %d turn %d due %d, before the previous turn settled at %d", u.Agent, u.Turn, u.DueNs, previous)
		}
		settled[[2]int{u.Agent, u.Turn}] = u.SettledNs
	}
	if history != 5 {
		t.Errorf("%d history users rows, want 5", history)
	}
}

func checkV2Calls(t *testing.T, calls []callRow, work string) {
	t.Helper()
	type key struct{ agent, turn, call int }
	followed := map[key]bool{}
	for _, c := range calls {
		followed[key{c.Agent, c.Turn, c.Call - 1}] = true
	}
	verified := map[string]int{}
	history := 0
	for _, c := range calls {
		if c.History != (c.Turn < historyTurns[c.Agent]) {
			t.Errorf("agent %d turn %d call %d: history %v", c.Agent, c.Turn, c.Call, c.History)
		}
		if c.History {
			history++
			if c.Kind != nil {
				t.Errorf("history call %+v", c)
			}
		}
		if c.Done != "flushed" || c.DoneDueNs != c.DueNs {
			t.Errorf("agent %d turn %d call %d: done %q due at %d, reply due at %d", c.Agent, c.Turn, c.Call, c.Done, c.DoneDueNs, c.DueNs)
		}
		if c.Kind == nil {
			continue
		}
		if c.Proof != "verified" || !followed[key{c.Agent, c.Turn, c.Call}] {
			t.Errorf("%s agent %d turn %d: proof %q", *c.Kind, c.Agent, c.Turn, c.Proof)
		}
		verified[*c.Kind]++
		if *c.Kind == "edit" {
			notes, err := os.ReadFile(filepath.Join(work, fmt.Sprintf("agent-%d", c.Agent), "notes.txt"))
			if err != nil {
				t.Fatal(err)
			}
			if want := fmt.Sprintf("done-%d;", c.Turn-historyTurns[c.Agent]); !strings.Contains(string(notes), want) {
				t.Errorf("agent %d notes lack %q", c.Agent, want)
			}
		}
	}
	if history != 5 {
		t.Errorf("%d history calls, want 5", history)
	}
	for _, kind := range []string{"shell", "read", "edit"} {
		if verified[kind] < len(historyTurns) {
			t.Errorf("%d %s calls, want at least one per agent", verified[kind], kind)
		}
	}
}

func TestVersion2Faults(t *testing.T) {
	skipUnlessE2E(t)
	cases := []struct {
		name, fault, phase, state, reason string
		level, agent                      int
		turnTimeout                       time.Duration
	}{
		{"settle-failed", "settle-failed=2", "settle", "", "turn 0 of agent 2 as failed: settle-failed fault", 2, 2, 5 * time.Second},
		{"no-settle", "no-settle=1", "deadline", "Settling", "deadline: Settling", 1, 1, time.Second},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			planDir := writePlan(t, v2Spec(c.turnTimeout))
			s := goSession(t, planDir, c.fault, "--settle", "--work-dir", workDir(t))
			for level := range c.level {
				if level > 0 {
					s.run.send(map[string]any{"type": "next"})
				}
				expectLevel(t, s, level, 0)
			}
			s.run.send(map[string]any{"type": "next"})
			s.run.expect("level")
			f := s.finishFailed(t)
			if f.str("phase") != c.phase || !strings.Contains(f.str("reason"), c.reason) || f.num("level") != int64(c.level) ||
				f.num("agent") != int64(c.agent) || f.num("turn") != 0 {
				t.Errorf("failed = %v, want phase %q, reason %q, level %d, agent %d turn 0", f, c.phase, c.reason, c.level, c.agent)
			}
			if c.state != "" && f.str("state") != c.state {
				t.Errorf("state %q, want %q", f.str("state"), c.state)
			}
			if r := readRunFile(t, s.out); len(r.Levels) != c.level || r.Status != "failed" {
				t.Errorf("run.json status %q with %d levels, want %d", r.Status, len(r.Levels), c.level)
			}
		})
	}
}
