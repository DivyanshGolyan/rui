package null

import (
	"context"
	"encoding/json"
	"fmt"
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
	input  []any
}

func (s *session) openAgent(id int) {
	ctx, cancel := context.WithCancel(s.ctx)
	s.agents[id] = &agent{id: id, ctx: ctx, cancel: cancel}
}

func (s *session) runTurn(a *agent, turn int, text string) {
	defer s.turns.Done()
	if err := s.play(a, text); err != nil && a.ctx.Err() == nil {
		fmt.Fprintf(s.cfg.stderr, "loadgen null: agent %d turn %d: %v\n", a.id, turn, err)
	}
}

func (s *session) play(a *agent, text string) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.input = append(a.input, message{Role: "user", Content: []inputText{{Type: "input_text", Text: text}}})
	for round := 0; ; round++ {
		id := a.id
		body, err := buildRequest(s.cfg.preamble, a.input, s.cfg.fault.on("skip-result-id", id))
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
			a.input = append(a.input, item)
		}
		if r.tool == nil {
			return nil
		}
		sleep, size, err := shellFor(r.tool.Arguments)
		if err != nil {
			return err
		}
		if !s.cfg.fault.on("early-result", id) {
			if err := sleepCtx(a.ctx, sleep); err != nil {
				return err
			}
		}
		a.input = append(a.input, functionOutputItem{Type: "function_call_output", CallID: r.tool.CallID, Output: outputFor(size)})
	}
}

var (
	sleepRE  = regexp.MustCompile(`^sleep ([0-9]+(?:\.[0-9]+)?)`)
	outputRE = regexp.MustCompile(`(?:^|&& )printf '%0([1-9][0-9]*)d' 0`)
)

func shellFor(arguments string) (time.Duration, int, error) {
	var args map[string]any
	if err := json.Unmarshal([]byte(arguments), &args); err != nil {
		return 0, 0, fmt.Errorf("tool arguments: %w", err)
	}
	cmd, _ := args["cmd"].(string)
	var sleep time.Duration
	if m := sleepRE.FindStringSubmatch(cmd); m != nil {
		d, err := time.ParseDuration(m[1] + "s")
		if err != nil {
			return 0, 0, err
		}
		sleep = d
	}
	var size int
	if m := outputRE.FindStringSubmatch(cmd); m != nil {
		n, err := strconv.Atoi(m[1])
		if err != nil {
			return 0, 0, err
		}
		size = n
	}
	return sleep, size, nil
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
