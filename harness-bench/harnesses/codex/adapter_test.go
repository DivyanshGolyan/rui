package main

import (
	"bytes"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestServerMessages(t *testing.T) {
	const completed = `{"method":"turn/completed","params":{"threadId":"t","turn":{"status":"completed"}}}`
	const started = `{"id":1,"result":{"turn":{}}}`
	const accepted = `{"type":"accepted","agent":3,"turn":2}` + "\n"
	failed := func(reason string) string {
		return `{"type":"settled","agent":3,"turn":2,"status":"failed","reason":"` + reason + `"}` + "\n"
	}
	done := `{"type":"settled","agent":3,"turn":2,"status":"done"}` + "\n"
	for _, c := range []struct {
		name  string
		lines []string
		want  string
		fatal string
	}{
		{name: "completed", lines: []string{started, completed}, want: accepted + done},
		{name: "completed before turn/start returns", lines: []string{completed, started}, want: accepted + done},
		{name: "failed turn", want: accepted + failed("boom"), lines: []string{started,
			`{"method":"turn/completed","params":{"threadId":"t","turn":{"status":"failed","error":{"message":"boom"}}}}`}},
		{name: "interrupted turn", want: accepted + failed("turn interrupted"), lines: []string{started,
			`{"method":"turn/completed","params":{"threadId":"t","turn":{"status":"interrupted"}}}`}},
		{name: "error notification", want: accepted + failed("broke"), lines: []string{started,
			`{"method":"error","params":{"threadId":"t","error":{"message":"broke"}}}`, completed}},
		{name: "reroute", want: accepted + failed("model rerouted from a to b"), lines: []string{started,
			`{"method":"model/rerouted","params":{"threadId":"t","fromModel":"a","toModel":"b"}}`, completed}},
		{name: "turn/start refused", lines: []string{`{"id":1,"error":{"code":1,"message":"no"}}`},
			want: `{"type":"error","agent":3,"turn":2,"reason":"no"}` + "\n"},
		{name: "approval request", fatal: "item/fileChange/requestApproval",
			lines: []string{`{"method":"item/fileChange/requestApproval","id":7,"params":{}}`}},
		{name: "error outside a turn", fatal: "outside a turn: broke",
			lines: []string{`{"method":"error","params":{"threadId":"other","error":{"message":"broke"}}}`}},
	} {
		t.Run(c.name, func(t *testing.T) {
			var users bytes.Buffer
			a := newAdapter("/work", io.Discard)
			a.attach(&users)
			a.agents[3] = &thread{id: "t", agent: 3}
			a.threads["t"] = a.agents[3]
			if err := a.submit(request{Type: "submit", Agent: 3, Turn: 2, Text: "x"}); err != nil {
				t.Fatal(err)
			}
			var fatal error
			for _, line := range c.lines {
				if err := a.receive([]byte(line)); err != nil {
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

func TestThreadStartsWithTheFirstMessage(t *testing.T) {
	var server, users bytes.Buffer
	a := newAdapter("/work", &server)
	a.attach(&users)
	sent := func(out *bytes.Buffer, want ...string) {
		t.Helper()
		got := out.String()
		out.Reset()
		var lines string
		for _, line := range want {
			lines += line + "\n"
		}
		if got != lines {
			t.Fatalf("sent %q, want %q", got, lines)
		}
	}
	handle := func(m request) {
		t.Helper()
		if done, err := a.handle(m); done || err != nil {
			t.Fatal(done, err)
		}
	}
	receive := func(line string) {
		t.Helper()
		if err := a.receive([]byte(line)); err != nil {
			t.Fatal(err)
		}
	}

	handle(request{Type: "open", Agent: 3})
	sent(&users, `{"type":"opened","agent":3}`)
	if _, err := a.handle(request{Type: "open", Agent: 3}); err == nil || !strings.Contains(err.Error(), "already open") {
		t.Fatalf("second open: %v", err)
	}
	sent(&server)

	handle(request{Type: "submit", Agent: 3, Turn: 0, Text: "x"})
	sent(&server, `{"id":1,"method":"thread/start","params":{"approvalPolicy":"never","cwd":"/work/agent-3","ephemeral":false,"sandbox":"danger-full-access"}}`)
	if _, err := a.handle(request{Type: "submit", Agent: 3, Turn: 1, Text: "y"}); err == nil || !strings.Contains(err.Error(), "not open and idle") {
		t.Fatalf("submit while the thread is starting: %v", err)
	}
	sent(&server)

	receive(`{"id":1,"result":{"thread":{"id":"t"},"approvalPolicy":"never","sandbox":{"type":"dangerFullAccess"}}}`)
	sent(&server, `{"id":2,"method":"turn/start","params":{"input":[{"text":"x","type":"text"}],"threadId":"t"}}`)
	sent(&users)
	receive(`{"id":2,"result":{"turn":{}}}`)
	receive(`{"method":"turn/completed","params":{"threadId":"t","turn":{"status":"completed"}}}`)
	sent(&users, `{"type":"accepted","agent":3,"turn":0}`, `{"type":"settled","agent":3,"turn":0,"status":"done"}`)

	handle(request{Type: "submit", Agent: 3, Turn: 1, Text: "y"})
	sent(&server, `{"id":3,"method":"turn/start","params":{"input":[{"text":"y","type":"text"}],"threadId":"t"}}`)
}

func TestRefusedThreadStartIsFatal(t *testing.T) {
	var server bytes.Buffer
	a := newAdapter("/work", &server)
	a.attach(io.Discard)
	for _, m := range []request{{Type: "open", Agent: 3}, {Type: "submit", Agent: 3, Text: "x"}} {
		if _, err := a.handle(m); err != nil {
			t.Fatal(err)
		}
	}
	server.Reset()
	err := a.receive([]byte(`{"id":1,"error":{"code":1,"message":"no"}}`))
	if err == nil || !strings.Contains(err.Error(), "thread/start for agent 3: no") {
		t.Fatalf("got %v", err)
	}
	if server.Len() != 0 {
		t.Errorf("sent %q after the refusal", server.String())
	}
}

func TestCloseOfAnAgentWithoutAMessage(t *testing.T) {
	var server bytes.Buffer
	a := newAdapter("/work", &server)
	a.attach(io.Discard)
	if _, err := a.handle(request{Type: "open", Agent: 3}); err != nil {
		t.Fatal(err)
	}
	done, err := a.handle(request{Type: "close", Agent: 3})
	if !done || err != nil || server.Len() != 0 {
		t.Fatalf("done %v, error %v, sent %q", done, err, server.String())
	}
}

func TestEarlyServerExitReportsItsStderr(t *testing.T) {
	root := t.TempDir()
	write := func(name, data string, mode os.FileMode) string {
		path := filepath.Join(root, name)
		if err := os.WriteFile(path, []byte(data), mode); err != nil {
			t.Fatal(err)
		}
		return path
	}
	codex := write("codex", "#!/bin/sh\necho dying words >&2\nexit 3\n", 0o700)
	catalog := write("models.json", `{"models":[{"slug":"gpt-5.5"}]}`, 0o600)
	config := write("config.json", `{"state_dir":"`+root+`/state","socket":"`+root+`/s","model":"m"}`, 0o600)
	err := run([]string{"--config", config, "--codex", codex, "--catalog", catalog}, io.Discard)
	if err == nil || !strings.Contains(err.Error(), "dying words") || !strings.Contains(err.Error(), "exit status 3") {
		t.Fatalf("got %v", err)
	}
}
