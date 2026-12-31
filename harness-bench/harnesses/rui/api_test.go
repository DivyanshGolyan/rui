package main

import (
	"bufio"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"reflect"
	"testing"
	"time"
)

func TestAdapterRequests(t *testing.T) {
	for _, shell := range []bool{false, true} {
		h := &host{socket: filepath.Join(t.TempDir(), "host.sock"), version: "wire", store: "store"}
		ln, err := net.ListenUnix("unix", &net.UnixAddr{Net: "unix", Name: h.socket})
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		deadline := time.Now().Add(30 * time.Second)
		ln.SetDeadline(deadline)
		a := newAdapter(config{Agents: 1, Model: "model", Shell: shell}, h)
		a.lines = []*watchLine{{sent: 1}}
		sender, receiver := net.Pipe()
		defer sender.Close()
		defer receiver.Close()
		a.conn = sender
		receiver.SetDeadline(deadline)
		d := json.NewDecoder(receiver)
		go a.open(0)
		for _, path := range []string{"/v1/configure", "/v1/message"} {
			conn, err := ln.Accept()
			if err != nil {
				t.Fatal(err)
			}
			conn.SetDeadline(deadline)
			request, err := http.ReadRequest(bufio.NewReader(conn))
			if err != nil {
				t.Fatal(err)
			}
			var body map[string]any
			if err := json.NewDecoder(request.Body).Decode(&body); err != nil {
				t.Fatal(err)
			}
			if request.URL.Path != path || request.Header.Get("X-Rui-Wire-Version") != "wire" ||
				request.Header.Values("X-Rui-Environment-Bytes") != nil ||
				body["store"] != "store" || body["version"] != "wire" {
				t.Fatalf("bad request: %v %v", request, body)
			}
			if path == "/v1/configure" {
				tools := []any{}
				if shell {
					tools = append(tools, "shell")
				}
				want := map[string]any{"connection": "codex", "model": "model", "tools": tools, "permissionMode": "bypass", "effort": "medium"}
				if body["key"] != "c0" || !reflect.DeepEqual(body["configuration"], want) {
					t.Fatal(body)
				}
			} else if body["session"] != "s" || body["key"] != "m0-0" {
				t.Fatal(body)
			}
			io.WriteString(conn, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n"+`{"answer":{"status":"accepted","session":"s"}}`)
			conn.Close()
			var event output
			if err := d.Decode(&event); err != nil {
				t.Fatal(err)
			}
			if path == "/v1/configure" && event.Type == "opened" {
				a.submit(input{Agent: 0, Text: "hello"})
			} else if path != "/v1/message" || event.Type != "accepted" {
				t.Fatal(event)
			}
		}
	}
}
