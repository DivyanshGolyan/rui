package core

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func explicitShellProfile(t *testing.T) *Profile {
	t.Helper()
	data := edit(minimalProfile, shellTool, `
		"shell_open":{"name":"shell","arguments":"{\"operation\":\"open\",\"directory\":${agent_dir}}"},
		"shell":{"name":"shell","arguments":"{\"operation\":\"run\",\"id\":${shell_id},\"cmd\":${command}}","result_contains":"Exit code: 0."},
		"read":{"name":"shell","arguments":"{\"operation\":\"run\",\"id\":${shell_id},\"cmd\":\"cat ${path|raw}\"}"}`)
	p, err := parseProfile([]byte(edit(data, `"users":"rui"`, `"users":"line"`)))
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func shellDirectories(t *testing.T, plan *Plan) []string {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	work := t.TempDir()
	dirs := make([]string, len(plan.Agents))
	for i := range dirs {
		dirs[i] = filepath.Join(root, fmt.Sprintf(`folder "%d"`, i))
		if err := os.Mkdir(dirs[i], 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(dirs[i], filepath.Join(work, fmt.Sprintf("agent-%d", i))); err != nil {
			t.Fatal(err)
		}
	}
	if err := plan.SetWorkDir(work); err != nil {
		t.Fatal(err)
	}
	return dirs
}

func shellOutput(t *testing.T, id, dir string) string {
	t.Helper()
	output, err := json.Marshal(map[string]string{"id": id, "directory": dir, "guidance": "fixture"})
	if err != nil {
		t.Fatal(err)
	}
	return string(output)
}

func TestShellIDStaysWithAgentAcrossHistory(t *testing.T) {
	profile := explicitShellProfile(t)
	var agents [][]Step
	for i := range 2 {
		seed := row(i, 0, 0, 0, fmt.Sprintf("seed %d", i), nil)
		seed.History = true
		read := mustAction(t, `{"kind":"read","path":"file","sleep_ns":0,"output_bytes":0}`)
		run := shellAct("pwd", 0)
		read.Proof, run.Proof = "contents", fmt.Sprintf("dir %d", i)
		agents = append(agents, []Step{seed, row(i, 1, 0, 7, fmt.Sprintf("ask %d", i), read),
			row(i, 1, 1, 0, "", run), row(i, 1, 2, 0, "", nil)})
	}
	plan := fixedPlan(agents...)
	plan.Header.Version, plan.Header.HistoryTurnsParallel = 2, 2
	dirs := shellDirectories(t, plan)
	if err := plan.Prepare(profile); err != nil {
		t.Fatal(err)
	}
	if n := plan.HistoryTurns(); n != 2 {
		t.Fatalf("got %d history turns, want 2", n)
	}
	m := NewMachine(plan, profile)
	ids := []string{"0123456789abcdef0123456789abcdef", "fedcba9876543210fedcba9876543210"}
	var opened [2]Result
	for _, effect := range m.Step(Seed{}) {
		s := effect.(Submit)
		i := s.Agent
		m.Step(Accepted{Agent: i})
		r := m.Step(req(s.Text, 0))[0].(Reply)
		var args struct{ Operation, Directory string }
		if r.ToolName != "shell" || r.Call != 0 || !r.Step.History ||
			json.Unmarshal([]byte(r.Arguments), &args) != nil || args.Operation != "open" || args.Directory != dirs[i] {
			t.Fatalf("unexpected setup %+v", r)
		}
		m.Step(ArgsWriting{ResponseID: r.ResponseID})
		m.Step(Sent{ResponseID: r.ResponseID})
		opened[i] = res(r.ResponseID+"-call", shellOutput(t, ids[i], dirs[i]))
	}
	for _, i := range []int{1, 0} {
		effects := m.Step(req(fmt.Sprintf("seed %d", i), 0, opened[i]))
		r := effects[1].(Reply)
		if r.Call != 1 || r.ToolName != "" || !r.Step.History {
			t.Fatalf("unexpected history answer %+v", r)
		}
		m.Step(Sent{ResponseID: r.ResponseID})
		m.Step(Settled{Agent: i})
	}
	runScript(t, m, []stepCase{{"start", Start{}, []Effect{SubmitAt{Agent: 0, At: 7}, SubmitAt{Agent: 1, At: 7}}}})
	for i := range 2 {
		prompt := fmt.Sprintf("ask %d", i)
		m.Step(Due{Agent: i, Now: 7})
		m.Step(Accepted{Agent: i, Turn: 1, Now: 7})
		var results []Result
		outputs := []string{"contents", fmt.Sprintf("Exit code: 0.\ndir %d", i)}
		for call, cmd := range []string{"cat file", "pwd"} {
			effects := m.Step(req(prompt, 7, results...))
			r := effects[len(effects)-1].(Reply)
			want := fmt.Sprintf(`{"operation":"run","id":"%s","cmd":"%s"}`, ids[i], cmd)
			if r.Agent != i || r.Call != call || r.ToolName != "shell" || r.Arguments != want {
				t.Fatalf("agent %d call %d got %+v, want %s", i, call, r, want)
			}
			m.Step(ArgsWriting{ResponseID: r.ResponseID, Now: 7})
			m.Step(Sent{ResponseID: r.ResponseID, Now: 7})
			results = append(results, res(r.ResponseID+"-call", outputs[call]))
		}
		effects := m.Step(req(prompt, 7, results...))
		if len(effects) != 2 || effects[0].(Proof).State != "verified" || effects[1].(Reply).ToolName != "" {
			t.Fatalf("agent %d expected verified command and answer, got %+v", i, effects)
		}
		m.Step(Sent{ResponseID: effects[1].(Reply).ResponseID, Now: 7})
		m.Step(Settled{Agent: i, Turn: 1, Now: 7})
	}
}

func TestShellOpenRequiresMatchingResult(t *testing.T) {
	profile := explicitShellProfile(t)
	plan := oneTool(shellAct("pwd", 0))
	dir := shellDirectories(t, plan)[0]
	if err := plan.Prepare(profile); err != nil {
		t.Fatal(err)
	}
	const id = "0123456789abcdef0123456789abcdef"
	valid := shellOutput(t, id, dir)
	for _, output := range []string{
		"error", `{}`, shellOutput(t, "bad", dir), shellOutput(t, "A"+id[1:], dir),
		shellOutput(t, id, dir+"/other"), valid,
	} {
		m := NewMachine(plan, profile)
		runScript(t, m, oneAgentStart())
		r := m.Step(req("go", 1001))[0].(Reply)
		m.Step(ArgsWriting{ResponseID: r.ResponseID, Now: 1002})
		m.Step(Sent{ResponseID: r.ResponseID, Now: 1003})
		effects := m.Step(req("go", 1004, res(r.ResponseID+"-call", output)))
		if output == valid {
			if len(effects) != 2 || effects[0] != (Proof{ResponseID: r.ResponseID, State: "verified"}) || effects[1].(Reply).Call != 1 {
				t.Fatalf("valid setup returned %+v", effects)
			}
		} else if failure, ok := effects[0].(Fail); !ok || failure.Phase != "request" || len(effects) != 1 {
			t.Errorf("accepted %q with effects %+v", output, effects)
		}
	}
}

func TestShellSetupOnlyForMappedActionsThatNeedAnID(t *testing.T) {
	profile := explicitShellProfile(t)
	if err := fixedPlan([]Step{row(0, 0, 0, 0, "chat", nil)}).Prepare(profile); err != nil {
		t.Fatal(err)
	}
	plan := oneTool(shellAct("ls", 0))
	if err := plan.Prepare(profile); err == nil {
		t.Fatal("accepted a shell call without an agent directory")
	}
	shellDirectories(t, plan)
	profile.Tools["shell_open"] = Tool{Name: "shell", Arguments: `{"id":${shell_id}}`}
	if err := plan.Prepare(profile); err == nil {
		t.Fatal("accepted a shell setup requiring its own result")
	}
	delete(profile.Tools, "shell_open")
	if err := plan.Prepare(profile); err == nil {
		t.Fatal("accepted a shell call without a setup mapping")
	}
}

func TestShellSetupStartsTheFirstDependentTurn(t *testing.T) {
	profile := explicitShellProfile(t)
	profile.Tools["skill"] = testProfile.Tools["skill"]
	plan := fixedPlan([]Step{
		row(0, 0, 0, 3, "chat", nil),
		row(0, 1, 0, 0, "tools", skillAct(0)),
		row(0, 1, 1, 0, "", shellAct("pwd", 0)),
		row(0, 1, 2, 0, "", nil),
	})
	shellDirectories(t, plan)
	if err := plan.Prepare(profile); err != nil {
		t.Fatal(err)
	}
	rows := plan.Agents[0]
	if len(rows) != 5 || rows[0].Action != nil || rows[0].OffsetNs != 3 || rows[1].Prompt != "tools" || rows[2].Prompt != "" {
		t.Fatalf("unexpected setup or prompt placement %+v", rows)
	}
	for call, kind := range []string{"shell_open", "skill", "shell", ""} {
		s := rows[call+1]
		var got string
		if s.Action != nil {
			got = s.Action.Kind
		}
		if s.Turn != 1 || s.Call != call || got != kind {
			t.Fatalf("want call %d of kind %q, got %+v", call, kind, s)
		}
	}
}

func TestShellSetupRejectsRegularFile(t *testing.T) {
	work := t.TempDir()
	if err := os.WriteFile(filepath.Join(work, "agent-0"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	plan := oneTool(shellAct("pwd", 0))
	if err := plan.SetWorkDir(work); err != nil {
		t.Fatal(err)
	}
	if err := plan.Prepare(explicitShellProfile(t)); err == nil || !strings.Contains(err.Error(), "not a directory") {
		t.Fatalf("expected to reject a regular file as the shell directory, got %v", err)
	}
}

func TestShellOpenIsReservedForProfileSetup(t *testing.T) {
	plan := oneTool(mustAction(t, `{"kind":"shell_open","sleep_ns":0,"output_bytes":0}`))
	shellDirectories(t, plan)
	if err := plan.Prepare(explicitShellProfile(t)); err == nil || !strings.Contains(err.Error(), "shell_open is reserved") {
		t.Fatalf("expected to reject workload-supplied shell_open, got %v", err)
	}
}
