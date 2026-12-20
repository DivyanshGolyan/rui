package core

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

const (
	validHeader = `{"version":1,"profile":"rui","agents":2,"mode":"fixed","warmup_ns":0,"window_ns":0,"turn_timeout_ns":600000000000,"drain_ns":0,"cutoff_reply_bytes":0,"reply_line":"reply "}`
	shellAction = `{"kind":"shell","command":"true","description":"d","sleep_ns":0,"output_bytes":3}`
	row0        = `{"agent":0,"turn":0,"call":0,"offset_ns":100,"prompt":"p0","first_ns":10,"finish_ns":20,"reply_bytes":5,"action":` + shellAction + `}`
	row1        = `{"agent":0,"turn":0,"call":1,"first_ns":10,"events_per_s":5,"reply_bytes":6,"action":null}`
	row2        = `{"agent":1,"turn":0,"call":0,"offset_ns":0,"prompt":"p1","first_ns":1,"finish_ns":1,"reply_bytes":7,"action":null}`
	turnRow     = `{"agent":0,"turn":1,"call":0,"prompt":"p2","first_ns":1,"finish_ns":1,"reply_bytes":1,"action":null}`
	callAfter   = `{"agent":0,"turn":0,"call":2,"first_ns":1,"events_per_s":1,"reply_bytes":1,"action":null}`
	agentMid    = `{"agent":1,"turn":1,"call":0,"offset_ns":0,"prompt":"p1","first_ns":1,"finish_ns":1,"reply_bytes":1,"action":null}`
)

func writePlanFiles(t *testing.T, header, rows string) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "plan.json"), []byte(header), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "steps.ndjson"), []byte(rows), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func lines(rows ...string) string { return strings.Join(rows, "\n") + "\n" }

func edit(s, old, repl string) string { return strings.Replace(s, old, repl, 1) }

func digestOf(parts ...string) string {
	sum := sha256.New()
	for _, p := range parts {
		sum.Write([]byte(p))
	}
	return hex.EncodeToString(sum.Sum(nil))
}

func TestLoadPlanValid(t *testing.T) {
	rows := lines(row0, row1, row2)
	p, err := LoadPlan(writePlanFiles(t, validHeader, rows))
	if err != nil {
		t.Fatalf("LoadPlan: %v", err)
	}
	wantHeader := Header{Version: 1, Profile: "rui", Agents: 2, Mode: "fixed", TurnTimeoutNs: 600000000000, ReplyLine: "reply "}
	if !reflect.DeepEqual(p.Header, wantHeader) {
		t.Errorf("header = %+v, want %+v", p.Header, wantHeader)
	}
	wantAgents := [][]Step{
		{
			{
				Agent: 0, Turn: 0, Call: 0, OffsetNs: 100, Prompt: "p0", FirstNs: 10, FinishNs: 20, HasFinish: true, ReplyBytes: 5,
				Action: &Action{Kind: "shell", OutputBytes: 3, Fields: map[string]json.RawMessage{
					"kind":         json.RawMessage(`"shell"`),
					"command":      json.RawMessage(`"true"`),
					"description":  json.RawMessage(`"d"`),
					"sleep_ns":     json.RawMessage(`0`),
					"output_bytes": json.RawMessage(`3`),
				}},
			},
			{Agent: 0, Turn: 0, Call: 1, FirstNs: 10, EventsPerS: 5, ReplyBytes: 6},
		},
		{
			{Agent: 1, Turn: 0, Call: 0, Prompt: "p1", FirstNs: 1, FinishNs: 1, HasFinish: true, ReplyBytes: 7},
		},
	}
	if !reflect.DeepEqual(p.Agents, wantAgents) {
		t.Errorf("agents = %+v, want %+v", p.Agents, wantAgents)
	}
	if want := digestOf(validHeader, rows); p.Digest != want {
		t.Errorf("digest = %s, want %s", p.Digest, want)
	}
}

func TestLoadPlanWithoutTrailingNewline(t *testing.T) {
	rows := strings.TrimSuffix(lines(row0, row1, row2), "\n")
	p, err := LoadPlan(writePlanFiles(t, validHeader, rows))
	if err != nil {
		t.Fatalf("LoadPlan: %v", err)
	}
	if len(p.Agents) != 2 || len(p.Agents[0]) != 2 || len(p.Agents[1]) != 1 {
		t.Errorf("agents shape = %d agents, want 2 with rows 2 and 1", len(p.Agents))
	}
	if want := digestOf(validHeader, rows); p.Digest != want {
		t.Errorf("digest = %s, want %s", p.Digest, want)
	}
}

func TestLoadPlanLongRow(t *testing.T) {
	prompt := strings.Repeat("x", 100000)
	long := edit(row0, `"prompt":"p0"`, `"prompt":"`+prompt+`"`)
	p, err := LoadPlan(writePlanFiles(t, validHeader, lines(long, row1, row2)))
	if err != nil {
		t.Fatalf("LoadPlan: %v", err)
	}
	if got := p.Agents[0][0].Prompt; got != prompt {
		t.Errorf("prompt has %d bytes, want %d", len(got), len(prompt))
	}
}

func TestLoadPlanRejects(t *testing.T) {
	timedNoCutoff := edit(edit(validHeader, `"mode":"fixed"`, `"mode":"timed"`), `"window_ns":0`, `"window_ns":1000`)
	timedNoWindow := edit(validHeader, `"mode":"fixed"`, `"mode":"timed"`)
	cases := []struct {
		name, header, rows, want string
	}{
		{"header is null", "null", lines(row0, row1, row2), "must be a JSON object"},
		{"header is not closed", `{"version":1,`, lines(row0, row1, row2), "unexpected end of JSON input"},
		{"header unknown key", edit(validHeader, `"reply_line":"reply "}`, `"reply_line":"reply ","extra":1}`), lines(row0, row1, row2), "unknown field"},
		{"header missing reply_line", edit(validHeader, `,"reply_line":"reply "`, ``), lines(row0, row1, row2), `missing key "reply_line"`},
		{"version 2", edit(validHeader, `"version":1`, `"version":2`), lines(row0, row1, row2), "version 2 is not 1"},
		{"profile empty", edit(validHeader, `"profile":"rui"`, `"profile":""`), lines(row0, row1, row2), "profile is empty"},
		{"agents 0", edit(validHeader, `"agents":2`, `"agents":0`), lines(row0, row1, row2), "agents must be at least 1"},
		{"reply_line empty", edit(validHeader, `"reply_line":"reply "`, `"reply_line":""`), lines(row0, row1, row2), "reply_line is empty"},
		{"reply_line multibyte", edit(validHeader, `"reply_line":"reply "`, `"reply_line":"abc€def"`), lines(row0, row1, row2), "reply_line must be printable ASCII"},
		{"reply_line newline", edit(validHeader, `"reply_line":"reply "`, `"reply_line":"abc\ndef"`), lines(row0, row1, row2), "reply_line must be printable ASCII"},
		{"reply_line delete", edit(validHeader, `"reply_line":"reply "`, `"reply_line":"abc\u007fdef"`), lines(row0, row1, row2), "reply_line must be printable ASCII"},
		{"turn_timeout_ns 0", edit(validHeader, `"turn_timeout_ns":600000000000`, `"turn_timeout_ns":0`), lines(row0, row1, row2), "turn_timeout_ns must be positive"},
		{"drain_ns negative", edit(validHeader, `"drain_ns":0`, `"drain_ns":-1`), lines(row0, row1, row2), "must not be negative"},
		{"mode burst", edit(validHeader, `"mode":"fixed"`, `"mode":"burst"`), lines(row0, row1, row2), `mode "burst" is not timed or fixed`},
		{"fixed with window", edit(validHeader, `"window_ns":0`, `"window_ns":5`), lines(row0, row1, row2), "fixed plans need"},
		{"timed without cutoff", timedNoCutoff, lines(row0, row1, row2), "timed plans need window_ns and cutoff_reply_bytes above 0"},
		{"timed without window", timedNoWindow, lines(row0, row1, row2), "timed plans need window_ns and cutoff_reply_bytes above 0"},

		{"first row is agent 1", validHeader, lines(row2, row0, row1), "the first row must be agent 0 turn 0 call 0"},
		{"first row is call 1", validHeader, lines(row1, row0, row2), "the first row must be agent 0 turn 0 call 0"},
		{"agent beyond plan", validHeader, lines(row0, row1, edit(row2, `"agent":1`, `"agent":2`)), "agent 2 is beyond the 2 agents in plan.json"},
		{"agent skipped", edit(validHeader, `"agents":2`, `"agents":3`), lines(row0, row1, edit(row2, `"agent":1`, `"agent":2`)), "out of order: agent 2 turn 0 call 0 after agent 0 turn 0 call 1"},
		{"too few agents", edit(validHeader, `"agents":2`, `"agents":3`), lines(row0, row1, row2), "has rows for 2 agents, plan.json says 3"},
		{"tool call then next agent", validHeader, lines(row0, row2), "agent 0 ends with a tool call, not a final answer"},
		{"tool call then next turn", validHeader, lines(row0, turnRow, row2), "agent 0 turn 0 ends with a tool call, not a final answer"},
		{"call after final answer", validHeader, lines(row0, row1, callAfter, row2), "agent 0 turn 0 call 2 follows a final answer"},
		{"call gap", validHeader, lines(row0, callAfter), "out of order: agent 0 turn 0 call 2 after agent 0 turn 0 call 0"},
		{"agent starts mid-turn", validHeader, lines(row0, row1, agentMid), "out of order: agent 1 must start at turn 0 call 0"},
		{"last agent ends with tool call", validHeader, lines(row0, row1, edit(row2, `"action":null`, `"action":`+shellAction)), "steps.ndjson: agent 1 ends with a tool call, not a final answer"},

		{"offset missing on first row", validHeader, lines(row0, row1, edit(row2, `"offset_ns":0,`, ``)), "offset_ns is required on an agent's first row"},
		{"offset null on first row", validHeader, lines(row0, row1, edit(row2, `"offset_ns":0`, `"offset_ns":null`)), "offset_ns is required on an agent's first row"},
		{"offset on later row", validHeader, lines(row0, edit(row1, `"call":1,`, `"call":1,"offset_ns":5,`), row2), "offset_ns is only allowed on an agent's first row"},
		{"offset negative", validHeader, lines(edit(row0, `"offset_ns":100`, `"offset_ns":-1`), row1, row2), "offset_ns must not be negative"},

		{"prompt missing on call 0", validHeader, lines(edit(row0, `"prompt":"p0",`, ``), row1, row2), "prompt is required on call 0"},
		{"prompt empty on call 0", validHeader, lines(edit(row0, `"prompt":"p0"`, `"prompt":""`), row1, row2), "prompt is required on call 0"},
		{"prompt on call 1", validHeader, lines(row0, edit(row1, `"call":1,`, `"call":1,"prompt":"x",`), row2), "prompt is only allowed on call 0"},
		{"duplicate prompt", validHeader, lines(row0, row1, edit(row2, `"prompt":"p1"`, `"prompt":"p0"`)), "duplicate prompt on agent 1 turn 0"},

		{"finish_ns and events_per_s", validHeader, lines(row0, edit(row1, `"events_per_s":5`, `"finish_ns":30,"events_per_s":5`), row2), "give finish_ns or events_per_s, not both"},
		{"neither finish_ns nor events_per_s", validHeader, lines(row0, edit(row1, `"events_per_s":5,`, ``), row2), "finish_ns or events_per_s is required"},
		{"finish_ns before first_ns", validHeader, lines(edit(row0, `"finish_ns":20`, `"finish_ns":5`), row1, row2), "finish_ns is before first_ns"},
		{"events_per_s zero", validHeader, lines(row0, edit(row1, `"events_per_s":5`, `"events_per_s":0`), row2), "events_per_s must be positive"},

		{"action is not an object", validHeader, lines(edit(row0, shellAction, `"shell"`), row1, row2), "action must be an object or null"},
		{"action kind missing", validHeader, lines(edit(row0, `"kind":"shell",`, ``), row1, row2), `missing key "kind"`},
		{"action kind empty", validHeader, lines(edit(row0, `"kind":"shell"`, `"kind":""`), row1, row2), "action kind is empty"},
		{"action sleep_ns negative", validHeader, lines(edit(row0, `"sleep_ns":0`, `"sleep_ns":-1`), row1, row2), "action sleep_ns and output_bytes must not be negative"},
		{"action output_bytes negative", validHeader, lines(edit(row0, `"output_bytes":3`, `"output_bytes":-1`), row1, row2), "action sleep_ns and output_bytes must not be negative"},
		{"action sleep_ns wrong type", validHeader, lines(edit(row0, `"sleep_ns":0`, `"sleep_ns":"0"`), row1, row2), "action sleep_ns:"},
		{"action sleep_ns null", validHeader, lines(edit(row0, `"sleep_ns":0`, `"sleep_ns":null`), row1, row2), `missing key "sleep_ns"`},

		{"row missing reply_bytes", validHeader, lines(row0, edit(row1, `"reply_bytes":6,`, ``), row2), `missing key "reply_bytes"`},
		{"row unknown key", validHeader, lines(row0, edit(row1, `"call":1,`, `"call":1,"extra":1,`), row2), "unknown field"},
		{"row agent null", validHeader, lines(edit(row0, `"agent":0`, `"agent":null`), row1, row2), "must not be null"},
		{"row turn negative", validHeader, lines(row0, edit(row1, `"turn":0`, `"turn":-1`), row2), "agent, turn and call must not be negative"},
		{"row first_ns negative", validHeader, lines(row0, edit(row1, `"first_ns":10`, `"first_ns":-1`), row2), "first_ns must not be negative"},
		{"row reply_bytes negative", validHeader, lines(row0, edit(row1, `"reply_bytes":6`, `"reply_bytes":-1`), row2), "reply_bytes must not be negative"},
		{"blank line", validHeader, lines(row0, "", row1, row2), "steps.ndjson line 2:"},
		{"row is not closed", validHeader, lines(row0, `{"agent":0`, row2), "steps.ndjson line 2:"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			header := c.header
			if header == "" {
				header = validHeader
			}
			_, err := LoadPlan(writePlanFiles(t, header, c.rows))
			if err == nil {
				t.Fatalf("LoadPlan accepted the plan, want error containing %q", c.want)
			}
			if !strings.Contains(err.Error(), c.want) {
				t.Errorf("error = %q, want it to contain %q", err, c.want)
			}
		})
	}
}
