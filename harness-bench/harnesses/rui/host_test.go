package main

import (
	"bufio"
	"errors"
	"os/exec"
	"sync"
	"testing"
)

func TestStopReportsHowTheHostExited(t *testing.T) {
	for _, c := range []struct {
		name, script, want string
	}{
		{"clean", "trap 'exit 0' TERM; echo; while :; do sleep 0.01; done", ""},
		{"nonzero", "trap 'exit 3' TERM; echo; while :; do sleep 0.01; done", "exit status 3"},
		{"signal", "echo; exec sleep 60", "signal: terminated"},
	} {
		t.Run(c.name, func(t *testing.T) {
			h := &host{cmd: exec.Command("/bin/sh", "-c", c.script), exited: make(chan struct{})}
			out, err := h.cmd.StdoutPipe()
			if err != nil {
				t.Fatal(err)
			}
			if err := h.cmd.Start(); err != nil {
				t.Fatal(err)
			}
			if _, err := bufio.NewReader(out).ReadString('\n'); err != nil {
				h.cmd.Process.Kill()
				t.Fatal(err)
			}
			go h.wait(&sync.WaitGroup{})

			err = h.stop()
			var exit *exec.ExitError
			switch {
			case c.want == "" && err != nil:
				t.Fatalf("stop: %v", err)
			case c.want != "" && (!errors.As(err, &exit) || exit.String() != c.want):
				t.Fatalf("stop: %v, want %s", err, c.want)
			}
		})
	}
}
