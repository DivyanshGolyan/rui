package run

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"testing"
	"time"

	"rui/tests/loadgen/clock"
	"rui/tests/loadgen/codec/responses"
	"rui/tests/loadgen/core"
)

var errFlush = errors.New("flush failed")

const cancelled = "stream cancelled by the harness"

type flakyFlusher struct {
	deadline  time.Time
	header    http.Header
	body      bytes.Buffer
	pending   []byte
	flushes   int
	failWrite func(p []byte) bool
	failFlush func(pending []byte, flush int) bool
	cancelOn  []byte
	cancel    context.CancelFunc
}

func (w *flakyFlusher) SetWriteDeadline(deadline time.Time) error {
	w.deadline = deadline
	return nil
}

func (w *flakyFlusher) Header() http.Header { return w.header }

func (w *flakyFlusher) WriteHeader(int) {}

func (w *flakyFlusher) Write(p []byte) (int, error) {
	if w.failWrite != nil && w.failWrite(p) {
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
			w := &flakyFlusher{header: http.Header{}, failWrite: tc.failWrite, failFlush: tc.failFlush, cancelOn: tc.cancelOn, cancel: cancel}
			sse := responses.NewStream(responses.Reply{ResponseID: "resp-1", Text: responses.Text("abc ", 200)})
			var tm timing
			recv := clock.Now()
			d.stream(ctx, w, "resp-1", sse, recv, tc.step, &tm, 0)
			event := (<-d.events).(replyDone)
			got := event.ev
			if tm.DueNs != dueAt(recv, tc.step, sse.Len(), sse.Len()-2) || tm.DoneDueNs != dueAt(recv, tc.step, sse.Len(), sse.Len()-1) {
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

func TestBlockedTrailerKeepsCompletion(t *testing.T) {
	for _, mode := range []string{"fixed", "timed"} {
		t.Run(mode, func(t *testing.T) {
			budget := int64(100 * time.Millisecond)
			header := core.Header{Mode: mode, TurnTimeoutNs: budget, DrainNs: budget}
			if mode == "timed" {
				header.TurnTimeoutNs = int64(time.Minute)
			}
			start := clock.Now()
			d := &driver{plan: &core.Plan{Header: header}, endNs: start, stop: make(chan struct{}), events: make(chan any, 2)}
			w := &flakyFlusher{}
			blocked := false
			w.failFlush = func(p []byte, _ int) bool {
				if !bytes.Contains(p, []byte("[DONE]")) {
					return false
				}
				if w.deadline.IsZero() || time.Until(w.deadline) > time.Second {
					t.Fatalf("unbounded deadline %v", w.deadline)
				}
				blocked = true
				<-time.After(time.Until(w.deadline))
				return true
			}
			var tm timing
			d.stream(context.Background(), w, "r1", responses.NewStream(responses.Reply{ResponseID: "r1", Text: "ok"}), start, core.Step{}, &tm, 0)
			sent := (<-d.events).(replyDone).ev.(core.Sent)
			trailer := (<-d.events).(trailerDone)
			if !blocked || trailer.t.DoneOutcome != "failed" || trailer.t.DoneFlushedNs != 0 || sent.Now != tm.SentNs || sent.Now >= start+budget {
				t.Fatalf("blocked=%v sent=%+v timing=%+v", blocked, sent, tm)
			}
		})
	}
}
