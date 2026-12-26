package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	startTimeout  = 60 * time.Second
	exitGrace     = 200 * time.Millisecond
	stopTimeout   = 120 * time.Second
	stderrLines   = 20
	watchPerLine  = 256
	defaultLines  = 32
	unreachedList = "http://127.0.0.1:1/api.json"
)

type host struct {
	cmd     *exec.Cmd
	exited  chan struct{}
	exitErr error
	socket  string
	store   string

	instance string
	version  string

	mu   sync.Mutex
	tail []string
}

func lineCount(agents int) int {
	return (agents + watchPerLine - 1) / watchPerLine
}

func startHost(cfg config, ruiPath string, stderr io.Writer) (*host, error) {
	binary, err := exec.LookPath(ruiPath)
	if err != nil {
		return nil, err
	}
	store, err := filepath.Abs(filepath.Join(cfg.StateDir, "store"))
	if err != nil {
		return nil, err
	}
	if err := os.Mkdir(store, 0o700); err != nil {
		return nil, fmt.Errorf("fresh store: %w", err)
	}
	args := []string{"host", "serve", "--store", store,
		"--set", "providers={}",
		"--set", "providers.codex.endpoint=" + cfg.ModelURL,
		"--set", "providers.codex.unauthenticated=true",
		"--set", "network.caFile=" + cfg.CAFile,
		"--set", "models.catalogUrl=" + unreachedList,
	}
	if n := lineCount(cfg.Agents); n > defaultLines {
		args = append(args, "--set", "interface.lineCapacity="+strconv.Itoa(n))
	}
	h := &host{cmd: exec.Command(binary, args...), exited: make(chan struct{})}
	h.cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
	out, err := h.cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	errs, err := h.cmd.StderrPipe()
	if err != nil {
		return nil, err
	}
	began := time.Now()
	if err := h.cmd.Start(); err != nil {
		return nil, err
	}

	ready := make(chan string, 1)
	var pipes sync.WaitGroup
	pipes.Add(2)
	go func() {
		defer pipes.Done()
		lines := bufio.NewReader(out)
		first, err := lines.ReadString('\n')
		if err == nil {
			ready <- strings.TrimSuffix(first, "\n")
		}
		io.Copy(io.Discard, lines)
	}()
	go func() {
		defer pipes.Done()
		h.drain(errs, stderr)
	}()
	go h.wait(&pipes)

	timer := time.NewTimer(startTimeout)
	defer timer.Stop()
	select {
	case line := <-ready:
		if err := h.parseReady(line); err != nil {
			h.kill()
			return nil, h.explain(err)
		}
	case <-h.exited:
		return nil, h.explain(errors.New("host exited before it was ready"))
	case <-timer.C:
		h.kill()
		return nil, h.explain(errors.New("host was not ready in time"))
	}
	fmt.Fprintf(stderr, "rui-adapter: host ready in %d ms\n", time.Since(began).Milliseconds())

	if err := h.readVersion(binary); err != nil {
		h.kill()
		return nil, h.explain(err)
	}
	return h, nil
}

func (h *host) wait(pipes *sync.WaitGroup) {
	pipes.Wait()
	h.exitErr = h.cmd.Wait()
	close(h.exited)
}

func (h *host) parseReady(line string) error {
	rest, ok := strings.CutPrefix(line, "ready instance=")
	if !ok {
		return fmt.Errorf("unexpected readiness line %q", line)
	}
	h.instance, rest, ok = strings.Cut(rest, " store=")
	if ok {
		h.store, rest, ok = strings.Cut(rest, " socket=")
	}
	if ok {
		h.socket, rest, ok = strings.Cut(rest, " active_capacity=")
	}
	if !ok || !strings.Contains(rest, " execution=enabled") {
		return fmt.Errorf("unexpected readiness line %q", line)
	}
	for _, field := range []*string{&h.store, &h.socket} {
		if raw, encoded := strings.CutPrefix(*field, "file:"); encoded {
			path, err := url.PathUnescape(raw)
			if err != nil {
				return err
			}
			*field = path
		}
	}
	return nil
}

func (h *host) readVersion(binary string) error {
	out, err := exec.Command(binary, "host", "status", "--store", h.store).Output()
	if err != nil {
		return fmt.Errorf("host status: %w", err)
	}
	var status struct {
		Version string `json:"version"`
		Status  string `json:"status"`
	}
	if err := json.Unmarshal(out, &status); err != nil || status.Version == "" || status.Status != "ready" {
		return fmt.Errorf("host status answered %s", out)
	}
	h.version = status.Version
	return nil
}

func (h *host) drain(from io.Reader, to io.Writer) {
	lines := bufio.NewReader(from)
	for {
		line, err := lines.ReadString('\n')
		if line != "" {
			io.WriteString(to, line)
			h.mu.Lock()
			if len(h.tail) == stderrLines {
				h.tail = h.tail[1:]
			}
			h.tail = append(h.tail, strings.TrimSuffix(line, "\n"))
			h.mu.Unlock()
		}
		if err != nil {
			return
		}
	}
}

func (h *host) explain(err error) error {
	select {
	case <-h.exited:
	case <-time.After(exitGrace):
		return err
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	return fmt.Errorf("%w (%v); last host stderr:\n%s", err, h.cmd.ProcessState, strings.Join(h.tail, "\n"))
}

func (h *host) stop() error {
	if err := h.cmd.Process.Signal(syscall.SIGTERM); err != nil {
		return err
	}
	select {
	case <-h.exited:
		if h.exitErr != nil {
			return h.explain(fmt.Errorf("host shutdown: %w", h.exitErr))
		}
		return nil
	case <-time.After(stopTimeout):
		h.kill()
		return errors.New("host ignored SIGTERM")
	}
}

func (h *host) kill() {
	h.cmd.Process.Kill()
	<-h.exited
}
