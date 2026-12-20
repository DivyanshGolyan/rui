package null

import (
	"context"
	"encoding/json"
	"fmt"
	"regexp"
	"sync/atomic"
	"time"
)

type agent struct {
	id     int
	ctx    context.Context
	cancel context.CancelFunc
	first  atomic.Bool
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
	var calls []call
	for {
		id := a.id
		body, err := buildRequest(s.cfg.preamble, text, calls, s.cfg.fault.on("skip-result-id", id))
		if err != nil {
			return err
		}
		copies := 1
		if len(calls) > 0 && s.cfg.fault.on("retry", id) {
			copies = 2
		}
		stall := s.cfg.fault.on("stall-reader", id) && a.first.CompareAndSwap(false, true)
		c, err := exchangeCopies(a.ctx, s.cfg, body, copies, stall)
		if err != nil {
			return err
		}
		if c == nil {
			return nil
		}
		if !s.cfg.fault.on("early-result", id) {
			d, err := sleepFor(c.Arguments)
			if err != nil {
				return err
			}
			if err := sleepCtx(a.ctx, d); err != nil {
				return err
			}
		}
		calls = append(calls, *c)
	}
}

var sleepRE = regexp.MustCompile(`^sleep ([0-9]+(?:\.[0-9]+)?)`)

func sleepFor(arguments string) (time.Duration, error) {
	var args map[string]any
	if err := json.Unmarshal([]byte(arguments), &args); err != nil {
		return 0, fmt.Errorf("tool arguments: %w", err)
	}
	cmd, _ := args["cmd"].(string)
	m := sleepRE.FindStringSubmatch(cmd)
	if m == nil {
		return 0, nil
	}
	return time.ParseDuration(m[1] + "s")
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
