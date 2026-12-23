package main

import (
	"bytes"
	"errors"
	"io"
	"strings"
	"testing"
)

type input struct{ bytes.Buffer }

func (*input) Close() error { return nil }

func running() (*adapter, *agent, *bytes.Buffer) {
	users := &bytes.Buffer{}
	a := newAdapter("/work", nil)
	a.attach(users)
	g := &agent{number: 3, session: "s", nextID: newSessionID, process: &process{stdin: &input{}, log: "/nowhere"}}
	a.agents[3], a.open = g, 1
	return a, g, users
}

func TestFxMessages(t *testing.T) {
	const commands = `{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"available_commands_update"}}}`
	const chunk = `{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk"}}}`
	const retry = `{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"session_info_update","_meta":{"fx":{"modelResponseRecovery":{"message":"again"}}}}}}`
	const ended = `{"id":3,"result":{"stopReason":"end_turn"}}`
	const accepted = `{"type":"accepted","agent":3,"turn":2}` + "\n"
	const done = `{"type":"settled","agent":3,"turn":2,"status":"done"}` + "\n"
	failed := func(reason string) string {
		return `{"type":"settled","agent":3,"turn":2,"status":"failed","reason":"` + reason + `"}` + "\n"
	}
	for _, c := range []struct {
		name  string
		lines []string
		want  string
		fatal string
	}{
		{name: "end of turn", lines: []string{commands, chunk, chunk, ended}, want: accepted + done},
		{name: "no update before the response", lines: []string{ended}, want: accepted + done},
		{name: "command list is not acceptance", lines: []string{commands}},
		{name: "other stop reason", lines: []string{`{"id":3,"result":{"stopReason":"refused"}}`},
			want: accepted + failed("stop reason refused")},
		{name: "retry", lines: []string{retry}, fatal: "fx is retrying a model call: again"},
		{name: "error before acceptance", lines: []string{`{"id":3,"error":{"message":"no"}}`},
			want: `{"type":"error","agent":3,"turn":2,"reason":"no"}` + "\n"},
		{name: "error during the turn", lines: []string{chunk, `{"id":3,"error":{"message":"broke"}}`},
			want: accepted + failed("broke")},
		{name: "permission request", fatal: "session/request_permission",
			lines: []string{`{"id":0,"method":"session/request_permission","params":{}}`}},
		{name: "unknown response", fatal: "unknown request", lines: []string{`{"id":9,"result":{}}`}},
	} {
		t.Run(c.name, func(t *testing.T) {
			a, g, users := running()
			if err := a.submit(request{Type: "submit", Agent: 3, Turn: 2, Text: "x"}); err != nil {
				t.Fatal(err)
			}
			var fatal error
			for _, line := range c.lines {
				if err := a.receive(g, []byte(line)); err != nil {
					fatal = err
				}
			}
			if (c.fatal == "") != (fatal == nil) || fatal != nil && !strings.Contains(fatal.Error(), c.fatal) {
				t.Fatalf("fatal: %v, want %q", fatal, c.fatal)
			}
			if users.String() != c.want {
				t.Errorf("sent %q, want %q", users.String(), c.want)
			}
		})
	}
}

func TestProcessDeathFailsTheTurn(t *testing.T) {
	for _, accept := range []bool{false, true} {
		a, g, users := running()
		if err := a.submit(request{Type: "submit", Agent: 3, Turn: 2, Text: "x"}); err != nil {
			t.Fatal(err)
		}
		g.accepted = accept
		if err := a.exited(g, errors.New("signal: killed")); err != nil {
			t.Fatal(err)
		}
		want := `"type":"error"`
		if accept {
			want = `"status":"failed"`
		}
		if got := users.String(); !strings.Contains(got, want) || !strings.Contains(got, "fx exited: signal: killed") {
			t.Errorf("accepted %t: sent %q", accept, got)
		}
	}
}

func TestOneStalledProcessDoesNotHoldTheOthers(t *testing.T) {
	a, g, users := running()
	unread, stdin := io.Pipe()
	defer unread.Close()
	a.agents[4], a.open = &agent{number: 4, session: "t", nextID: newSessionID, process: &process{stdin: stdin}}, 2
	for _, number := range []int{4, 3} {
		if err := a.submit(request{Type: "submit", Agent: number, Turn: 2, Text: "x"}); err != nil {
			t.Fatal(err)
		}
	}
	if err := a.receive(g, []byte(`{"id":3,"result":{"stopReason":"end_turn"}}`)); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(users.String(), `"settled","agent":3,"turn":2,"status":"done"`) {
		t.Errorf("sent %q", users.String())
	}
}

func TestProcessDeathBetweenTurnsStopsTheRun(t *testing.T) {
	a, g, users := running()
	if err := a.exited(g, errors.New("signal: killed")); err == nil || !strings.Contains(err.Error(), "agent 3, between turns: fx exited: signal: killed") {
		t.Errorf("open agent: %v", err)
	}
	if _, err := a.handle(request{Type: "close", Agent: 3}); err != nil {
		t.Fatal(err)
	}
	if err := a.exited(g, nil); err != nil {
		t.Errorf("closed agent: %v", err)
	}
	if users.Len() != 0 {
		t.Errorf("sent %q", users.String())
	}
}

func TestEarlyExitReportsItsStderr(t *testing.T) {
	root := t.TempDir()
	c := config{StateDir: root}
	fx := write(t, root, "fx", "#!/bin/sh\necho dying words >&2\nexit 3\n", 0o700)
	a := newAdapter(root, processes(c, fx, nil, starter()))
	a.attach(io.Discard)
	if err := mkdir(root, "agent-0"); err != nil {
		t.Fatal(err)
	}
	_ = a.start(0)
	err := <-a.fatal
	a.stop()
	if !strings.Contains(err.Error(), "dying words") || !strings.Contains(err.Error(), "exit status 3") {
		t.Fatalf("got %v", err)
	}
}
