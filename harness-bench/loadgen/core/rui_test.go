package core

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func executeRuiTool(t *testing.T, work string, e Reply) string {
	t.Helper()
	var args struct{ Operation, Directory, ID, Cmd string }
	if err := json.Unmarshal([]byte(e.Arguments), &args); err != nil {
		t.Fatal(err)
	}
	id := fmt.Sprintf("%032x", e.Agent+7)
	dir := filepath.Join(work, fmt.Sprintf("agent-%d", e.Agent))

	switch {
	case e.ToolName == "shell" && args.Operation == "open" && args.Directory == dir:
		data, _ := json.Marshal(map[string]string{"id": id, "directory": dir, "guidance": "example"})
		return string(data)
	case e.ToolName == "shell" && args.Operation == "run" && args.ID == id:
		cmd := exec.Command("sh", "-c", args.Cmd)
		cmd.Dir = dir
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("%s: %v %s", args.Cmd, err, out)
		}
		return "Bash succeeded. Exit code: 0.\nstdout:\n" + string(out)
	case e.ToolName == "read_transcript":
		return "[]"
	}
	t.Fatalf("unexpected tool %q %s", e.ToolName, e.Arguments)
	return ""
}

func runRuiPlan(t *testing.T, m *Machine, work string, events []Event) map[int][]string {
	t.Helper()
	prompts := map[int]string{}
	results := make(map[int][]Result)
	sequence := make(map[int][]string)
	for len(events) > 0 {
		effects := m.Step(events[0])
		events = events[1:]
		for _, effect := range effects {
			switch e := effect.(type) {
			case Seeded:
				events = append(events, Start{})
			case SubmitAt:
				events = append(events, Due{Agent: e.Agent})
			case Submit:
				prompts[e.Agent] = e.Text
				results[e.Agent] = nil
				events = append(events, Accepted{Agent: e.Agent, Turn: e.Turn}, req(e.Text, 0))
			case Fail:
				t.Fatal(e.Failure)
			case Reply:
				events = append(events, Sent{ResponseID: e.ResponseID})
				if e.ToolName == "" {
					sequence[e.Agent] = append(sequence[e.Agent], "answer")
					continue
				}
				if effects := m.Step(ArgsWriting{ResponseID: e.ResponseID}); len(effects) > 0 {
					t.Fatal(effects)
				}
				output := executeRuiTool(t, work, e)
				sequence[e.Agent] = append(sequence[e.Agent], e.Step.Action.Kind)
				results[e.Agent] = append(results[e.Agent], res(e.ResponseID+"-call", output))
				events = append(events, req(prompts[e.Agent], 0, results[e.Agent]...))
			}
		}
	}
	return sequence
}

func TestRuiShellWorkloads(t *testing.T) {
	for _, path := range []string{"../harness/rui.json", "../../harnesses/rui/harness.json"} {
		t.Run(path, func(t *testing.T) {
			profile, err := LoadProfile(path)
			if err != nil {
				t.Fatal(err)
			}
			root, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			work := filepath.Join(root, `a "quoted" path`)
			agents := make([][]Step, 2)
			for i := range agents {
				directory := filepath.Join(work, fmt.Sprintf("agent-%d", i))
				if err := os.MkdirAll(filepath.Join(directory, "demo"), 0700); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(directory, "demo/SKILL.md"), []byte("Synthetic check"), 0600); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(directory, "file"), []byte("before"), 0600); err != nil {
					t.Fatal(err)
				}
				first := row(i, 0, 0, 0, fmt.Sprintf("first %d", i), nil)
				first.History = profile.Users == "line"
				read := mustAction(t, `{"kind":"read","path":"file","sleep_ns":0,"output_bytes":0}`)
				run := mustAction(t, `{"kind":"shell","command":"pwd","description":"Check directory","sleep_ns":0,"output_bytes":0}`)
				run.Proof = directory
				agents[i] = []Step{first, row(i, 1, 0, 0, fmt.Sprintf("tools %d", i), read)}
				if profile.Users == "line" {
					read.Proof = "before"
					edit := mustAction(t, `{"kind":"edit","path":"file","old":"before","new":"after","sleep_ns":0,"output_bytes":0}`)
					agents[i] = append(agents[i], row(i, 1, 1, 0, "", edit))
				} else {
					transcript := mustAction(t, `{"kind":"read_transcript","sleep_ns":0,"output_bytes":0}`)
					agents[i] = append(agents[i], row(i, 1, 1, 0, "", transcript))
				}
				agents[i] = append(agents[i], row(i, 1, 2, 0, "", nil),
					row(i, 2, 0, 0, fmt.Sprintf("last %d", i), run), row(i, 2, 1, 0, "", nil))
			}
			plan := fixedPlan(agents...)
			plan.Header.HistoryTurnsParallel = 2
			if err := plan.SetWorkDir(work); err != nil {
				t.Fatal(err)
			}
			if err := plan.Prepare(profile); err != nil {
				t.Fatal(err)
			}
			m := NewMachine(plan, profile)
			var events []Event
			if profile.Users == "line" {
				events = []Event{Seed{}}
			} else {
				events = []Event{Start{}}
			}
			sequence := runRuiPlan(t, m, work, events)
			for i := range agents {
				want := "answer shell_open read read_transcript answer shell answer"
				if profile.Users == "line" {
					want = "shell_open answer read edit answer shell answer"
					data, err := os.ReadFile(filepath.Join(work, fmt.Sprintf("agent-%d", i), "file"))
					if err != nil || string(data) != "after" {
						t.Fatalf("edit produced %q: %v", data, err)
					}
				}
				if got := strings.Join(sequence[i], " "); got != want {
					t.Errorf("agent %d: %s, want %s", i, got, want)
				}
			}
		})
	}
}

func TestRuiConversationNeedsNoDirectory(t *testing.T) {
	profile := loadRuiProfile(t)
	plan := fixedPlan([]Step{row(0, 0, 0, 0, "hello", nil)})
	if err := plan.Prepare(profile); err != nil {
		t.Fatal(err)
	}
	sequence := runRuiPlan(t, NewMachine(plan, profile), "", []Event{Start{}})
	if got := strings.Join(sequence[0], " "); got != "answer" {
		t.Fatalf("unexpected calls %q", got)
	}
	command := mustAction(t, `{"kind":"shell","command":"true","description":"test","sleep_ns":0,"output_bytes":0}`)
	if err := oneTool(command).Prepare(profile); err == nil {
		t.Fatal("shell action accepted with no directory")
	}
}

func ruiWorkDir(t *testing.T) string {
	t.Helper()
	work, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(work, "agent-0"), 0700); err != nil {
		t.Fatal(err)
	}
	return work
}

func TestRuiShellOpenRequiresMatchingResult(t *testing.T) {
	p := loadRuiProfile(t)
	work := ruiWorkDir(t)
	dir := filepath.Join(work, "agent-0")
	alias := filepath.Join(t.TempDir(), "alias")
	if err := os.Symlink(work, alias); err != nil {
		t.Fatal(err)
	}
	linked := t.TempDir()
	if err := os.Symlink(dir, filepath.Join(linked, "agent-0")); err != nil {
		t.Fatal(err)
	}
	opened := func(id, path string) string {
		data, err := json.Marshal(map[string]string{"id": id, "directory": path})
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}
	for _, tc := range []struct {
		work, output string
		accepted     bool
	}{
		{work, opened(testShellID, dir), true},
		{alias, opened(testShellID, dir), true},
		{linked, opened(testShellID, dir), true},
		{work, `{}`, false},
		{work, opened("bad", dir), false},
		{alias, opened(testShellID, filepath.Join(work, "agent-1")), false},
		{work, `error`, false},
	} {
		plan := oneTool(mustAction(t, `{"kind":"shell","command":"true","description":"test","sleep_ns":0,"output_bytes":0}`))
		if err := plan.SetWorkDir(tc.work); err != nil {
			t.Fatal(err)
		}
		if err := plan.Prepare(p); err != nil {
			t.Fatal(err)
		}
		m := NewMachine(plan, p)
		runScript(t, m, oneAgentStart())
		reply := m.Step(req("go", 1001))[0].(Reply)
		m.Step(ArgsWriting{ResponseID: reply.ResponseID, Now: 1002})
		m.Step(Sent{ResponseID: reply.ResponseID, Now: 1003})
		effects := m.Step(req("go", 1004, res(reply.ResponseID+"-call", tc.output)))
		if tc.accepted {
			if len(effects) != 2 || effects[0] != (Proof{ResponseID: reply.ResponseID, State: "verified"}) {
				t.Errorf("work %q: expected verified setup, got %+v", tc.work, effects)
			}
			continue
		}
		if len(effects) != 1 {
			t.Fatalf("unexpected follow-up %+v", effects)
		}
		if failure, ok := effects[0].(Fail); !ok || failure.Phase != "request" {
			t.Fatalf("bad shell open accepted: %+v", effects)
		}
	}
}
