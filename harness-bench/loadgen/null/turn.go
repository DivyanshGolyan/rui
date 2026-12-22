package null

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

type agent struct {
	id     int
	ctx    context.Context
	cancel context.CancelFunc
	first  atomic.Bool
	mu     sync.Mutex
	input  transcript
}

func (s *session) openAgent(id int) {
	ctx, cancel := context.WithCancel(s.ctx)
	s.agents[id] = &agent{id: id, ctx: ctx, cancel: cancel}
}

func (s *session) runTurn(a *agent, turn int, text string) {
	defer s.turns.Done()
	err := s.play(a, text)
	if a.ctx.Err() != nil {
		return
	}
	if err != nil {
		fmt.Fprintf(s.cfg.stderr, "loadgen null: agent %d turn %d: %v\n", a.id, turn, err)
	}
	if !s.cfg.settle || s.cfg.fault.on("no-settle", a.id) {
		return
	}
	line := settled{Type: "settled", Agent: a.id, Turn: turn, Status: "done"}
	if s.cfg.fault.on("settle-failed", a.id) {
		line.Status, line.Reason = "failed", "settle-failed fault"
	} else if err != nil {
		line.Status, line.Reason = "failed", err.Error()
	}
	if err := s.send(line); err != nil && a.ctx.Err() == nil {
		fmt.Fprintf(s.cfg.stderr, "loadgen null: agent %d turn %d: %v\n", a.id, turn, err)
	}
}

func (s *session) play(a *agent, text string) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if len(a.input.encoded) == 0 {
		developer := message{Role: "developer", Content: []inputText{{Type: "input_text", Text: s.cfg.preamble}}}
		if err := a.input.add(developer); err != nil {
			return err
		}
	}
	if err := a.input.add(message{Role: "user", Content: []inputText{{Type: "input_text", Text: text}}}); err != nil {
		return err
	}
	for round := 0; ; round++ {
		id := a.id
		body, err := a.input.request(s.cfg.fault.on("skip-result-id", id))
		if err != nil {
			return err
		}
		copies := 1
		if round > 0 && s.cfg.fault.on("retry", id) {
			copies = 2
		}
		stall := s.cfg.fault.on("stall-reader", id) && a.first.CompareAndSwap(false, true)
		r, err := exchangeCopies(a.ctx, s.cfg, body, copies, stall)
		if err != nil {
			return err
		}
		for _, item := range r.items {
			if err := a.input.add(item); err != nil {
				return err
			}
		}
		if r.tool == nil {
			return nil
		}
		output, err := s.runTool(a, r.tool)
		if err != nil {
			return err
		}
		result := functionOutputItem{Type: "function_call_output", CallID: r.tool.CallID, Output: output}
		if err := a.input.add(result); err != nil {
			return err
		}
	}
}

func (s *session) runTool(a *agent, c *call) (string, error) {
	if c.Name == "read" || c.Name == "edit" {
		if s.cfg.workDir == "" {
			return "", fmt.Errorf("tool %s needs --work-dir", c.Name)
		}
		return fileTool(filepath.Join(s.cfg.workDir, fmt.Sprintf("agent-%d", a.id)), c)
	}
	sleep, token, size, err := shellFor(c.Arguments)
	if err != nil {
		return "", err
	}
	if !s.cfg.fault.on("early-result", a.id) {
		if err := sleepCtx(a.ctx, sleep); err != nil {
			return "", err
		}
	}
	return outputFor(token, size), nil
}

func fileTool(dir string, c *call) (string, error) {
	var args struct {
		Path string `json:"path"`
		Old  string `json:"old"`
		New  string `json:"new"`
	}
	if err := json.Unmarshal([]byte(c.Arguments), &args); err != nil {
		return "", fmt.Errorf("tool arguments: %w", err)
	}
	if !filepath.IsLocal(args.Path) {
		return "", fmt.Errorf("tool %s: path %q leaves the agent's directory", c.Name, args.Path)
	}
	path := filepath.Join(dir, args.Path)
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	if c.Name == "read" {
		return string(data), nil
	}
	if args.Old == "" || !bytes.Contains(data, []byte(args.Old)) {
		return "", fmt.Errorf("tool edit: %s does not hold %q", args.Path, args.Old)
	}
	data = bytes.Replace(data, []byte(args.Old), []byte(args.New), 1)
	if err := os.WriteFile(path, data, 0o644); err != nil {
		return "", err
	}
	return "ok", nil
}

var (
	sleepRE  = regexp.MustCompile(`^sleep ([0-9]+(?:\.[0-9]+)?)`)
	tokenRE  = regexp.MustCompile(`(?:^|&& (?:\{ )?)printf '%s\\n' (?:'([^']*)'|([A-Za-z0-9_.:/=+-]+));`)
	outputRE = regexp.MustCompile(`(?:^|&& |; )printf '%0([1-9][0-9]*)d' 0`)
)

func shellFor(arguments string) (sleep time.Duration, token string, size int, err error) {
	var args map[string]any
	if err := json.Unmarshal([]byte(arguments), &args); err != nil {
		return 0, "", 0, fmt.Errorf("tool arguments: %w", err)
	}
	cmd, _ := args["cmd"].(string)
	if m := sleepRE.FindStringSubmatch(cmd); m != nil {
		d, err := time.ParseDuration(m[1] + "s")
		if err != nil {
			return 0, "", 0, err
		}
		sleep = d
	}
	if m := tokenRE.FindStringSubmatch(cmd); m != nil {
		token = m[1] + m[2]
	}
	if m := outputRE.FindStringSubmatch(cmd); m != nil {
		n, err := strconv.Atoi(m[1])
		if err != nil {
			return 0, "", 0, err
		}
		size = n
	}
	return sleep, token, size, nil
}

func sleepCtx(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}
