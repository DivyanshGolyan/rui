package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"path/filepath"
	"testing"
	"time"
)

func TestAdapterRequestBytes(t *testing.T) {
	socket := filepath.Join(t.TempDir(), "host.sock")
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Net: "unix", Name: socket})
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	deadline := time.Now().Add(10 * time.Second)
	ln.SetDeadline(deadline)
	work := filepath.Join(t.TempDir(), `work "dir"`)
	a := newAdapter(config{Agents: 3, Model: "model", WorkDir: work},
		&host{socket: socket, version: "1a2b3c4d", store: "store-1"})
	a.lines = []*watchLine{{sent: 1}}
	sender, receiver := net.Pipe()
	defer sender.Close()
	defer receiver.Close()
	a.conn = sender
	receiver.SetDeadline(deadline)
	events := json.NewDecoder(receiver)

	exchange := func(want, event string) {
		t.Helper()
		conn, err := ln.AcceptUnix()
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		conn.SetDeadline(deadline)
		if _, err := io.WriteString(conn, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n"+`{"answer":{"status":"accepted","session":"session-2"}}`); err != nil {
			t.Fatal(err)
		}
		if err := conn.CloseWrite(); err != nil {
			t.Fatal(err)
		}
		got, err := io.ReadAll(conn)
		if err != nil {
			t.Fatal(err)
		}
		if string(got) != want {
			t.Errorf("request bytes:\n%q\nwant:\n%q", got, want)
		}
		var m output
		if err := events.Decode(&m); err != nil || m.Type != event || m.Agent != 2 {
			t.Fatalf("want %s for agent 2, got %+v, %v", event, m, err)
		}
	}

	workspace, err := json.Marshal(filepath.Join(work, "agent-2"))
	if err != nil {
		t.Fatal(err)
	}
	configure := `{"version":"1a2b3c4d","kind":"configure","store":"store-1","key":"c2","session":"","configuration":{"workspace":` + string(workspace) +
		`,"connection":"codex","model":"model","tools":["bash"],"permissionMode":"bypass","effort":"medium"}}`
	go a.open(2)
	exchange("POST /v1/configure HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: 1a2b3c4d\r\n"+
		fmt.Sprintf("Content-Length: %d\r\n\r\n", len(configure))+configure, "opened")

	message := `{"version":"1a2b3c4d","kind":"message","store":"store-1","key":"m2-4","session":"session-2","text":{"state":"value","value":"hi ☕\n"}}`
	a.submit(input{Agent: 2, Turn: 4, Text: "hi ☕\n"})
	exchange("POST /v1/message HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: 1a2b3c4d\r\n"+
		"X-Rui-Environment-Bytes: 0\r\n"+fmt.Sprintf("Content-Length: %d\r\n\r\n", len(message))+message, "accepted")
}
