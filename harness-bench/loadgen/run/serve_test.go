package run

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"testing"
	"time"

	"harnessbench/loadgen/clock"
	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/codec/responses"
	"harnessbench/loadgen/core"
)

var errFlush = errors.New("flush failed")

const cancelled = "stream cancelled by the harness"

type flakyFlusher struct {
	deadline      time.Time
	setDeadline   func(time.Time) error
	header        http.Header
	body          bytes.Buffer
	pending       []byte
	flushes       int
	failWrite     func(p []byte) bool
	failFlush     func(pending []byte, flush int) bool
	cancelOn      []byte
	cancel        context.CancelFunc
	cancelInWrite bool
}

func (w *flakyFlusher) SetWriteDeadline(deadline time.Time) error {
	if w.setDeadline != nil {
		if err := w.setDeadline(deadline); err != nil {
			return err
		}
	}
	w.deadline = deadline
	return nil
}

func (w *flakyFlusher) Header() http.Header { return w.header }

func (w *flakyFlusher) WriteHeader(int) {}

func (w *flakyFlusher) Write(p []byte) (int, error) {
	if w.failWrite != nil && w.failWrite(p) {
		return 0, errFlush
	}
	if w.cancelInWrite && bytes.Contains(p, w.cancelOn) {
		w.cancel()
		w.body.Write(p)
		return 0, errFlush
	}
	w.pending = append(w.pending, p...)
	return w.body.Write(p)
}

func (w *flakyFlusher) FlushError() error {
	w.flushes++
	pending := w.pending
	w.pending = nil
	if w.cancelOn != nil && bytes.Contains(pending, w.cancelOn) {
		w.cancel()
	}
	if w.failFlush != nil && w.failFlush(pending, w.flushes) {
		return errFlush
	}
	return nil
}

func TestStreamFlushError(t *testing.T) {
	done := []byte("data: [DONE]")
	completed := []byte("response.completed")
	paced := core.Step{EventsPerS: 1000}
	contains := func(part []byte) func([]byte, int) bool {
		return func(pending []byte, _ int) bool { return bytes.Contains(pending, part) }
	}
	firstFlush := func(_ []byte, flush int) bool { return flush == 1 }
	cases := []struct {
		name       string
		step       core.Step
		preCancel  bool
		cancelOn   []byte
		inWrite    bool
		settles    bool
		failWrite  func(p []byte) bool
		failFlush  func(pending []byte, flush int) bool
		outcome    string
		wantSent   bool
		wantDone   bool
		wantReason string
	}{
		{name: "completed batch flush", step: paced, failFlush: contains(completed), wantReason: errFlush.Error()},
		{name: "done batch flush", step: paced, failFlush: contains(done), wantSent: true, wantDone: true, outcome: "failed"},
		{name: "done batch write", step: paced, failWrite: func(p []byte) bool { return bytes.Contains(p, done) }, wantSent: true, outcome: "failed"},
		{name: "first batch flush", step: paced, failFlush: firstFlush, wantReason: errFlush.Error()},
		{name: "whole small reply due at once", failFlush: firstFlush, wantReason: errFlush.Error()},
		{name: "cancelled after completed batch", step: paced, cancelOn: completed, wantSent: true, outcome: "cancelled"},
		{name: "cancelled during completed batch flush", step: paced, cancelOn: completed, failFlush: contains(completed), settles: true, wantSent: true, outcome: "cancelled"},
		{name: "cancelled during completed batch flush, turn end not reported", step: paced, cancelOn: completed, failFlush: contains(completed), wantReason: cancelled},
		{name: "cancelled during completed batch write", step: paced, cancelOn: completed, inWrite: true, settles: true, wantSent: true, outcome: "cancelled"},
		{name: "cancelled during completed batch write, turn end not reported", step: paced, cancelOn: completed, inWrite: true, wantReason: cancelled},
		{name: "flushed trailer", step: paced, wantSent: true, wantDone: true, outcome: "flushed"},
		{name: "cutoff", wantSent: true, wantDone: true, outcome: "flushed"},
		{name: "cancelled before completed batch", step: paced, preCancel: true, wantReason: cancelled},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			if tc.preCancel {
				cancel()
			}
			d := &driver{plan: &core.Plan{Header: core.Header{TurnTimeoutNs: int64(5 * time.Second)}}, stop: make(chan struct{}), events: make(chan any, 3)}
			if tc.settles {
				d.plan.Header.Version, d.prof = 2, &core.Profile{Users: "line"}
			}
			w := &flakyFlusher{header: http.Header{}, failWrite: tc.failWrite, failFlush: tc.failFlush, cancelOn: tc.cancelOn, cancel: cancel, cancelInWrite: tc.inWrite}
			sse := responses.NewStream(codec.Reply{ResponseID: "resp-1", Text: codec.Text("abc ", 200)})
			var tm timing
			recv := clock.Now()
			d.stream(ctx, w, "resp-1", sse, recv, tc.step, &tm, 0)
			event := (<-d.events).(replyDone)
			got := event.ev
			if tm.DueNs != dueAt(recv, tc.step, sse.Len()-2, sse.Len()-2, sse.Len()-1) || tm.DoneDueNs != dueAt(recv, tc.step, sse.Len()-1, sse.Len()-1, sse.Len()-1) {
				t.Fatalf("wrong event deadlines %+v", tm)
			}
			if tc.wantSent {
				trailer := (<-d.events).(trailerDone)
				if trailer.t != tm || event.t.SentNs != tm.SentNs || tm.SentNs < tm.DueNs || tm.DoneOutcome != tc.outcome {
					t.Fatalf("completion %+v trailer %+v", event, trailer)
				}
				if (tm.DoneFlushedNs != 0) != (tc.outcome == "flushed") || (tm.DoneFlushedNs != 0 && tm.DoneFlushedNs < tm.SentNs) {
					t.Fatalf("invalid trailer flush %+v", tm)
				}
			} else if tm.SentNs != 0 || tm.DoneOutcome != "skipped" || len(d.events) != 0 {
				t.Fatalf("lost reply credited %+v", tm)
			}
			if bytes.Contains(w.body.Bytes(), done) != tc.wantDone {
				t.Fatalf("[DONE] delivered = %t, want %t", !tc.wantDone, tc.wantDone)
			}
			if tc.wantSent {
				sent, ok := got.(core.Sent)
				if !ok {
					t.Fatalf("stream = %#v, want core.Sent", got)
				}
				if sent.ResponseID != "resp-1" || sent.Now != tm.SentNs {
					t.Fatalf("Sent = %+v, want ResponseID resp-1 and Now %d", sent, tm.SentNs)
				}
				if !bytes.Contains(w.body.Bytes(), completed) || tm.ReplyBytes != w.body.Len() {
					t.Fatalf("delivered %d bytes, ReplyBytes = %d, want the reply before [DONE]", w.body.Len(), tm.ReplyBytes)
				}
				return
			}
			lost, ok := got.(core.Lost)
			if !ok {
				t.Fatalf("stream = %#v, want core.Lost", got)
			}
			if lost.Reason != tc.wantReason {
				t.Fatalf("Lost reason = %q, want %q", lost.Reason, tc.wantReason)
			}
		})
	}
}

func TestTrailerDeadlineKeepsCompletion(t *testing.T) {
	for _, tc := range []struct {
		name, mode, block         string
		history, stopWhileBlocked bool
		timeout, want             time.Duration
	}{
		{"fixed request", "fixed", "flush", false, false, 120 * time.Second, 120 * time.Second},
		{"timed drain", "timed", "flush", false, false, 120 * time.Second, 70 * time.Second},
		{"timed request", "timed", "flush", false, false, 40 * time.Second, 40 * time.Second},
		{"after stop", "levels", "flush", false, false, 120 * time.Second, 70 * time.Second},
		{"history after stop", "levels", "flush", true, false, 120 * time.Second, 70 * time.Second},
		{"stop during write", "levels", "write", false, true, 120 * time.Second, 70 * time.Second},
		{"stop during flush", "levels", "flush", false, true, 120 * time.Second, 70 * time.Second},
		{"stop during history", "levels", "flush", true, true, 120 * time.Second, 70 * time.Second},
		{"stop with shorter request", "levels", "flush", false, true, 40 * time.Second, 40 * time.Second},
		{"expired before attempt", "fixed", "flush", false, false, time.Second, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			header := core.Header{Mode: tc.mode, TurnTimeoutNs: int64(tc.timeout), DrainNs: int64(time.Minute)}
			d := &driver{plan: &core.Plan{Header: header}, events: make(chan any, 2)}
			recv := clock.Now() - int64(20*time.Second)
			end := recv + int64(10*time.Second)
			if tc.mode != "fixed" && !tc.stopWhileBlocked {
				d.drainAfter(end)
			}
			blocked, expire := make(chan struct{}), make(chan struct{})
			w := &flakyFlusher{}
			var expired time.Time
			block := func(p []byte) bool {
				if !bytes.Contains(p, []byte("[DONE]")) {
					return false
				}
				close(blocked)
				<-expire
				expired = w.deadline
				return true
			}
			if tc.block == "write" {
				w.failWrite = block
			} else {
				w.failFlush = func(p []byte, _ int) bool { return block(p) }
			}
			stream := responses.NewStream(codec.Reply{ResponseID: "r1", Text: "ok"})
			go d.stream(t.Context(), w, "r1", stream, recv, core.Step{History: tc.history}, &timing{}, 0)
			reply := (<-d.events).(replyDone)
			var trailer trailerDone
			select {
			case <-blocked:
				if tc.stopWhileBlocked {
					if !w.deadline.Equal(clock.At(recv).Add(tc.timeout)) {
						t.Errorf("initial deadline %v, want request limit", w.deadline)
					}
					d.drainAfter(end)
				}
				close(expire)
				trailer = (<-d.events).(trailerDone)
			case e := <-d.events:
				trailer = e.(trailerDone)
			}
			wantOutcome := "failed"
			var want time.Time
			if tc.want == 0 {
				wantOutcome = "skipped"
			} else {
				want = clock.At(recv).Add(tc.want)
			}
			if !expired.Equal(want) || !w.deadline.IsZero() || trailer.t.DoneOutcome != wantOutcome || trailer.t.DoneFlushedNs != 0 {
				t.Errorf("expired at %v, want %v, remaining deadline %v, trailer %+v", expired, want, w.deadline, trailer.t)
			}
			if sent, ok := reply.ev.(core.Sent); !ok || sent.Now == 0 || sent.Now != reply.t.SentNs || sent.Now != trailer.t.SentNs {
				t.Errorf("reply %+v, trailer %+v", reply, trailer)
			}
		})
	}
}
