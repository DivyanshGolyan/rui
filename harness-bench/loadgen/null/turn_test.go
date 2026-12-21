package null

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"harnessbench/loadgen/codec/responses"
)

func argsFor(cmd string) string {
	b, _ := json.Marshal(map[string]string{"cmd": cmd})
	return string(b)
}

func TestShellFor(t *testing.T) {
	tests := []struct {
		name       string
		args       string
		wantToken  string
		wantSleep  time.Duration
		wantOutput int
		wantErr    bool
	}{
		{name: "sleep then work", args: argsFor("sleep 0.05 && printf x"), wantSleep: 50 * time.Millisecond},
		{name: "whole seconds", args: argsFor("sleep 2"), wantSleep: 2 * time.Second},
		{name: "sleep not at the start", args: argsFor("echo sleep 3")},
		{name: "no sleep", args: argsFor("ls")},
		{name: "no cmd", args: `{}`},
		{name: "cmd not a string", args: `{"cmd":3}`},
		{name: "output only", args: argsFor("printf '%01024d' 0"), wantOutput: 1024},
		{name: "sleep and output", args: argsFor("sleep 5.0 && printf '%016384d' 0"), wantSleep: 5 * time.Second, wantOutput: 16384},
		{name: "fractional sleep and output", args: argsFor("sleep 12.5 && printf '%0256d' 0"), wantSleep: 12500 * time.Millisecond, wantOutput: 256},
		{name: "output not at the start", args: argsFor("echo printf '%01024d' 0")},
		{name: "zero width is not a size", args: argsFor("printf '%00d' 0")},
		{name: "token and output", args: argsFor(`printf '%s\n' P-1; printf '%08d' 0`), wantToken: "P-1", wantOutput: 8},
		{name: "quoted token after a sleep", args: argsFor(`sleep 1 && printf '%s\n' 'a b'; printf '%08d' 0`), wantSleep: time.Second, wantToken: "a b", wantOutput: 8},
		{name: "the plan's waiting shell command", args: argsFor(`sleep 5 && { printf '%s\n' P-2; printf '%08d' 0; }`), wantSleep: 5 * time.Second, wantToken: "P-2", wantOutput: 8},
		{name: "token not at the start", args: argsFor(`echo printf '%s\n' P-1;`)},
		{name: "not JSON", args: `{`, wantErr: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			sleep, token, output, err := shellFor(tc.args)
			if (err != nil) != tc.wantErr {
				t.Fatalf("shellFor(%s) error %v, want error %v", tc.args, err, tc.wantErr)
			}
			if sleep != tc.wantSleep || token != tc.wantToken || output != tc.wantOutput {
				t.Fatalf("shellFor(%s) = %v, %q, %d, want %v, %q, %d", tc.args, sleep, token, output, tc.wantSleep, tc.wantToken, tc.wantOutput)
			}
		})
	}
}

func TestSleepCtx(t *testing.T) {
	if err := sleepCtx(context.Background(), 0); err != nil {
		t.Fatalf("zero sleep: error %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := sleepCtx(ctx, time.Hour); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled sleep: error %v, want context.Canceled", err)
	}
}

func transcriptLines(items []decodedItem) []string {
	lines := make([]string, 0, len(items))
	for _, item := range items {
		switch item.Type {
		case "function_call":
			lines = append(lines, fmt.Sprintf("function_call: %s %s %s", item.Name, item.CallID, item.Args))
		case "function_call_output":
			lines = append(lines, fmt.Sprintf("function_call_output: %s %s", item.CallID, item.Output))
		default:
			var text string
			for _, c := range item.Content {
				text += c.Text
			}
			lines = append(lines, item.Role+": "+text)
		}
	}
	return lines
}

func TestPlayCumulativeRequests(t *testing.T) {
	const preamble = "preamble"
	cmd := "printf '%0512d' 0"
	var mu sync.Mutex
	var bodies [][]byte
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		mu.Lock()
		bodies = append(bodies, body)
		n := len(bodies)
		mu.Unlock()
		var req decodedRequest
		if err := json.Unmarshal(body, &req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		reply := responses.Reply{ResponseID: fmt.Sprintf("r%d", n), Text: fmt.Sprintf("step %d", n), ToolName: "Bash", Arguments: argsFor(cmd)}
		if k := len(req.Input); k > 0 && req.Input[k-1].Type == "function_call_output" {
			reply = responses.Reply{ResponseID: fmt.Sprintf("r%d", n), Text: fmt.Sprintf("answer %d", n)}
		}
		w.Header().Set("Content-Type", "text/event-stream")
		for _, ev := range replyEvents(reply) {
			if _, err := w.Write(ev); err != nil {
				return
			}
		}
	}))
	defer srv.Close()

	s := &session{ctx: t.Context(), cfg: config{url: srv.URL, client: srv.Client(), preamble: preamble, stderr: io.Discard}}
	a := &agent{id: 0, ctx: t.Context()}
	want := []string{"developer: " + preamble}
	var wants [][]string
	texts := []string{"first question", "second question", "third question"}
	for i, text := range texts {
		if err := s.play(a, text); err != nil {
			t.Fatalf("turn %d: error %v", i, err)
		}
		want = append(want, "user: "+text)
		wants = append(wants, slices.Clone(want))
		n := 2*i + 1
		want = append(want,
			fmt.Sprintf("assistant: step %d", n),
			fmt.Sprintf("function_call: Bash r%d-call %s", n, argsFor(cmd)),
			fmt.Sprintf("function_call_output: r%d-call %s", n, outputFor("", 512)),
		)
		wants = append(wants, slices.Clone(want))
		want = append(want, fmt.Sprintf("assistant: answer %d", n+1))
	}

	mu.Lock()
	got := bodies
	mu.Unlock()
	if len(got) != len(wants) {
		t.Fatalf("%d requests, want %d", len(got), len(wants))
	}
	for k, body := range got {
		var req decodedRequest
		if err := json.Unmarshal(body, &req); err != nil {
			t.Fatalf("request %d is not JSON: %v", k, err)
		}
		if lines := transcriptLines(req.Input); !slices.Equal(lines, wants[k]) {
			t.Fatalf("request %d items %q, want %q", k, lines, wants[k])
		}
		if k > 0 && len(body) <= len(got[k-1]) {
			t.Fatalf("request %d is %d bytes, not larger than request %d at %d bytes", k, len(body), k-1, len(got[k-1]))
		}
	}
}

func TestRunTool(t *testing.T) {
	work := t.TempDir()
	dir := filepath.Join(work, "agent-2")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "f.txt"), []byte("one one\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	s := &session{cfg: config{workDir: work}}
	a := &agent{id: 2, ctx: t.Context()}
	steps := []struct {
		name, tool, args, want, err string
	}{
		{"read", "read", `{"path":"f.txt"}`, "one one\n", ""},
		{"edit once", "edit", `{"path":"f.txt","old":"one","new":"two"}`, "ok", ""},
		{"read the edit", "read", `{"path":"f.txt"}`, "two one\n", ""},
		{"edit what is not there", "edit", `{"path":"f.txt","old":"three","new":"x"}`, "", "does not hold"},
		{"edit nothing", "edit", `{"path":"f.txt","old":"","new":"x"}`, "", "does not hold"},
		{"outside", "read", `{"path":"../f.txt"}`, "", "leaves the agent's directory"},
		{"missing", "read", `{"path":"g.txt"}`, "", "no such file"},
		{"shell", "bash", `{"cmd":"printf '%s\\n' P-9; printf '%03d' 0"}`, bashOutput + "P-9\n000", ""},
	}
	for _, step := range steps {
		got, err := s.runTool(a, &call{Name: step.tool, Arguments: step.args})
		if got != step.want || (err == nil) != (step.err == "") || (err != nil && !strings.Contains(err.Error(), step.err)) {
			t.Fatalf("%s: %q, %v; want %q, %q", step.name, got, err, step.want, step.err)
		}
	}
}
