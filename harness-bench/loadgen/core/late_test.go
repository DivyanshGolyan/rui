package core

import (
	"fmt"
	"testing"
)

const limit = 1000 * ms

type lateRun struct {
	levelRun
	now  int64
	turn int
}

func startLate(t *testing.T, turns int, delayLimit, settle int64, action *Action) *lateRun {
	t.Helper()
	rows := []Step{historyRow(0, 0, "a0")}
	for turn := 1; turn <= turns; turn++ {
		if action != nil {
			s := row(0, turn, 0, 0, fmt.Sprint("a", turn), action)
			answer := row(0, turn, 1, 0, "", nil)
			s.FinishNs, answer.FinishNs = 400*ms, 400*ms
			rows = append(rows, s, answer)
			continue
		}
		s := row(0, turn, 0, 0, fmt.Sprint("a", turn), nil)
		s.FinishNs = 400 * ms
		rows = append(rows, s)
	}
	p := &Plan{Header: Header{Version: 2, Profile: "null", Agents: 1, Mode: "levels", Levels: []int{1},
		WindowNs: 100000 * ms, MaxWindowNs: 100000 * ms, DelayLimitNs: delayLimit, SettleNs: settle, CutoffReplyBytes: 128,
		TurnTimeoutNs: 1000000 * ms, HistoryTurnsParallel: 1}, Agents: [][]Step{rows}}
	r := &lateRun{levelRun{t, NewMachine(p, lineProfile)}, 1000 * ms, 1}
	r.m.Step(Start{Now: r.now})
	r.m.Step(Opened{Now: r.now})
	r.levelRun.turn(0, 0, "a0", r.now)
	r.now += 400 * ms
	return r
}

func closed(effs []Effect) bool {
	for _, e := range effs {
		if _, ok := e.(Measured); ok {
			return true
		}
	}
	return false
}

func (r *lateRun) step(ev Event) bool {
	r.t.Helper()
	return closed(r.m.Step(ev))
}

func (r *lateRun) answer(message, finish int64) (byMessage, byFinish bool) {
	r.t.Helper()
	if r.turn == 1 {
		r.step(Due{Agent: 0, Now: r.now})
	}
	r.step(Accepted{Agent: 0, Turn: r.turn, Now: r.now})
	r.now += message
	effs := r.m.Step(req(fmt.Sprint("a", r.turn), r.now))
	var id string
	for _, e := range effs {
		if reply, ok := e.(Reply); ok {
			id = reply.ResponseID
		}
	}
	byMessage = closed(effs)
	r.now += 400 * ms
	r.step(Sent{ResponseID: id, Now: r.now})
	r.now += finish
	byFinish = r.step(Settled{Agent: 0, Turn: r.turn, Now: r.now})
	r.turn++
	return
}

func TestDoomedAtTheThreshold(t *testing.T) {
	tests := []struct {
		name            string
		limit           int64
		message, finish int64
		doomed          bool
	}{
		{"passing", limit, limit - 1, limit - 1, false},
		{"late messages", limit, limit, 0, true},
		{"late finishes", limit, 0, limit, true},
		{"no limit in the plan", 0, 5 * limit, 5 * limit, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := startLate(t, 200, tt.limit, 0, nil)
			late := 0
			for range 30 {
				byMessage, byFinish := r.answer(tt.message, tt.finish)
				for i, step := range []struct {
					delay  int64
					closed bool
				}{{tt.message, byMessage}, {tt.finish, byFinish}} {
					if step.delay >= limit {
						late++
					}
					threshold := tt.doomed && 100*late > r.m.late.most
					if step.closed != threshold {
						t.Fatalf("step %d: late %d of at most %d, closed %v", i, late, r.m.late.most, step.closed)
					}
					if threshold {
						return
					}
				}
			}
			if tt.doomed {
				t.Fatal("never closed")
			}
		})
	}
}

func (r *lateRun) callTool(message int64) (sent int64) {
	r.t.Helper()
	r.step(Due{Agent: 0, Now: r.now})
	r.step(Accepted{Agent: 0, Turn: 1, Now: r.now})
	reply := r.request("a1", r.now+message)
	r.step(ArgsWriting{ResponseID: reply.ResponseID, Now: r.now + message})
	sent = r.now + message + 400*ms
	r.step(Sent{ResponseID: reply.ResponseID, Now: sent})
	return sent
}

func TestWaitingAndCarriedStepsCount(t *testing.T) {
	const settle = 10000 * ms
	begin := int64(1400*ms + settle)
	shell := func(sleep int64) *Action { return shellAct("true", sleep) }

	t.Run("a waiting tool result counts once its pause and the limit have passed", func(t *testing.T) {
		r := startLate(t, 4, limit, 0, shell(5000*ms))
		late := r.callTool(0) + 5000*ms + limit + closeSlackNs
		if r.step(Tick{Now: late - 1}) {
			t.Fatal("closed early")
		}
		if !r.step(Tick{Now: late}) {
			t.Fatal("did not close")
		}
	})
	t.Run("a message waiting since before the window counts", func(t *testing.T) {
		r := startLate(t, 4, limit, settle, nil)
		r.step(Due{Agent: 0, Now: r.now})
		if r.step(Tick{Now: begin}) || !r.step(Tick{Now: begin + 500*ms}) {
			t.Fatal("want a close once a reply could have ended")
		}
	})
	t.Run("a step late and finished before the window does not count", func(t *testing.T) {
		r := startLate(t, 4, limit, settle, shell(20000*ms))
		r.callTool(2 * limit)
		if r.step(Tick{Now: begin + 500*ms}) || r.m.late.waiting+r.m.late.done != 0 {
			t.Fatalf("counted %d and %d", r.m.late.waiting, r.m.late.done)
		}
	})
}

func TestStepBoundIsNotBelowAHarnessWithoutDelay(t *testing.T) {
	r := startLate(t, 200, limit, 0, nil)
	steps := 0
	for r.now < r.m.beginNs+r.m.hdr.MaxWindowNs {
		if r.turn > 200 {
			break
		}
		r.answer(0, 0)
		steps += 2
	}
	if steps == 0 || r.m.late.most < steps {
		t.Fatalf("bound %d, steps %d", r.m.late.most, steps)
	}
}
