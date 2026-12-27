package run

import (
	"context"
	"crypto/sha256"
	"io"
	"net/http"
	"time"

	"harnessbench/loadgen/clock"
	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
)

func (d *driver) serveCall(w http.ResponseWriter, r *http.Request) {
	headersNs := clock.Now()
	d.handlers.RLock()
	defer d.handlers.RUnlock()
	if d.stopped() {
		http.Error(w, "runner stopped", http.StatusServiceUnavailable)
		return
	}
	body := sha256.New()
	scanned, err := d.codec.Scan(io.TeeReader(r.Body, body))
	receivedNs := clock.Now()
	if aux := d.prof.MatchAux(core.AuxRequest{Path: r.URL.Path, Model: scanned.Model, Tools: scanned.Tools,
		Object: scanned.Object, System: scanned.SystemText}); aux != nil {
		d.serveAux(w, r, scanned, aux, receivedNs)
		return
	}
	onModelPath := r.URL.Path == d.prof.Route.Path
	detail := describe(r, onModelPath, scanned, body)
	if r.Method != http.MethodPost || !onModelPath {
		d.events <- failure{Phase: "request", Reason: "undeclared call " + detail()}
		http.NotFound(w, r)
		return
	}
	if err != nil {
		d.events <- failure{Phase: "request", Reason: "request body: " + err.Error() + ": " + detail()}
		http.Error(w, "bad request body", http.StatusBadRequest)
		return
	}
	answer := make(chan core.Reply)
	d.events <- requestEvent{parts: scanned.Parts, bytes: scanned.Bytes, now: receivedNs, detail: detail, answer: answer}
	var rep core.Reply
	select {
	case rep = <-answer:
	case <-d.stop:
		return
	}
	gotNs := clock.Now()

	sse := d.codec.Stream(codec.Reply{
		ResponseID:  rep.ResponseID,
		Model:       scanned.Model,
		Text:        codec.Text(d.plan.Header.ReplyLine, rep.Step.ReplyBytes),
		ToolName:    rep.ToolName,
		Arguments:   rep.Arguments,
		StreamUsage: scanned.StreamUsage,
	})
	t := timing{
		RequestBytes: scanned.Bytes,
		HTTP:         r.Proto,
		HeadersNs:    headersNs,
		ReceivedNs:   receivedNs,
	}
	for _, kv := range d.codec.Header(rep.ResponseID) {
		w.Header().Set(kv[0], kv[1])
	}
	w.WriteHeader(http.StatusOK)
	d.stream(r.Context(), w, rep.ResponseID, sse, receivedNs, rep.Step, &t, gotNs-receivedNs)
}

func dueAt(recv int64, s core.Step, k, at, of int) int64 {
	switch {
	case s.HasFinish && of == 0:
		return recv + s.FinishNs
	case s.HasFinish:
		return recv + s.FirstNs + int64(at)*(s.FinishNs-s.FirstNs)/int64(of)
	case s.EventsPerS > 0:
		return recv + s.FirstNs + int64(float64(k)*1e9/s.EventsPerS)
	default:
		return recv + s.FirstNs
	}
}

type replyWriter struct {
	d       *driver
	ctx     context.Context
	w       http.ResponseWriter
	rc      *http.ResponseController
	timer   *time.Timer
	id      string
	sse     codec.Stream
	n       int
	recv    int64
	step    core.Step
	t       *timing
	buf     []byte
	prevEnd int64
}

func (d *driver) stream(ctx context.Context, w http.ResponseWriter, id string, sse codec.Stream, recv int64, step core.Step, t *timing, dispatchNs int64) {
	timer := time.NewTimer(0)
	defer timer.Stop()
	n := sse.Len()
	t.DoneOutcome = "skipped"
	if sse.End() == n-1 {
		t.DoneOutcome = "none"
	}
	s := &replyWriter{d: d, ctx: ctx, w: w, rc: http.NewResponseController(w), timer: timer, id: id, sse: sse, n: n, recv: recv, step: step, t: t}
	t.FirstDueNs = s.dueAt(0)
	t.DueNs = s.dueAt(sse.End())
	if sse.End() < n-1 {
		t.DoneDueNs = s.dueAt(n - 1)
	}
	term := s.writeReply()
	d.events <- replyDone{id: id, t: *t, dispatchNs: dispatchNs, ev: term}
	if _, ok := term.(core.Sent); !ok {
		return
	}
	s.writeDone()
	d.events <- trailerDone{id: id, t: *t}
}

func (s *replyWriter) dueAt(k int) int64 {
	at, of := k, s.n-1
	if s.d.plan.Header.Trailer == "immediate" {
		at, of = s.sse.Pace(k)
	}
	return dueAt(s.recv, s.step, k, at, of)
}

func (s *replyWriter) writeReply() core.Event {
	bodyEnd := s.sse.End() + 1
	for k := 0; k < bodyEnd; {
		if reason := s.d.waitUntil(s.ctx, s.timer, s.dueAt(k)); reason != "" {
			return core.Lost{ResponseID: s.id, Reason: reason}
		}
		now := clock.Now()
		end := k + 1
		for end < bodyEnd && s.dueAt(end) <= now {
			end++
		}
		if reason := s.write(k, end); reason != "" {
			return core.Lost{ResponseID: s.id, Reason: reason}
		}
		k = end
	}
	s.t.SentNs = s.prevEnd
	return core.Sent{ResponseID: s.id, Now: s.prevEnd}
}

func (s *replyWriter) trailerDeadline() int64 {
	h := s.d.plan.Header
	deadline := s.recv + h.TurnTimeoutNs
	if by := s.d.drainBy.Load(); by != 0 && !s.step.History {
		deadline = min(deadline, by)
	}
	return deadline
}

func (s *replyWriter) writeDone() {
	if s.sse.End() == s.n-1 {
		return
	}
	deadline := s.trailerDeadline()
	if s.t.DoneDueNs >= deadline {
		return
	}
	if s.d.waitUntil(s.ctx, s.timer, s.t.DoneDueNs) != "" {
		if clientCancelled(s.ctx) {
			s.t.DoneOutcome = "cancelled"
		}
		return
	}
	remaining := time.Duration(deadline - clock.Now())
	if remaining <= 0 {
		return
	}
	s.flushDone(time.Now().Add(remaining))
}

func (s *replyWriter) flushDone(deadline time.Time) {
	if err := s.rc.SetWriteDeadline(deadline); err != nil {
		s.t.DoneOutcome = "failed"
		return
	}
	defer s.rc.SetWriteDeadline(time.Time{})
	if s.write(s.n-1, s.n) != "" {
		s.t.DoneOutcome = "failed"
		return
	}
	s.t.DoneOutcome = "flushed"
	s.t.DoneFlushedNs = s.prevEnd
}

func (s *replyWriter) write(lo, hi int) string {
	s.buf = s.buf[:0]
	for j := lo; j < hi; j++ {
		s.buf = s.sse.Append(s.buf, j)
	}
	if idx := s.sse.ArgsIndex(); idx >= lo && idx < hi {
		s.d.events <- core.ArgsWriting{ResponseID: s.id, Now: clock.Now()}
	}
	begin := clock.Now()
	if lo == 0 {
		s.t.FirstNs = begin
	}
	from := s.dueAt(lo)
	if lo > 0 && s.prevEnd > from {
		from = s.prevEnd
	}
	if late := begin - from; late > s.t.SelfLateNs {
		s.t.SelfLateNs = late
	}
	n, err := s.w.Write(s.buf)
	if err != nil {
		n = 0
	} else {
		err = s.rc.Flush()
	}
	cancelledByClient := clientCancelled(s.ctx)
	if err != nil && cancelledByClient && hi == s.sse.End()+1 && core.ReportsSettlement(s.d.plan, s.d.prof) {
		n, err = len(s.buf), nil
	}
	s.t.ReplyBytes += n
	done := clock.Now()
	s.t.BlockedNs += done - begin
	s.prevEnd = done
	if err != nil {
		if cancelledByClient {
			return "stream cancelled by the harness"
		}
		return err.Error()
	}
	return ""
}

func (d *driver) waitUntil(ctx context.Context, timer *time.Timer, at int64) string {
	if reason := d.stopReason(ctx); reason != "" {
		return reason
	}
	if wait := at - clock.Now(); wait > 0 {
		timer.Reset(time.Duration(wait))
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
		case <-d.stop:
			timer.Stop()
		}
	}
	return d.stopReason(ctx)
}

func clientCancelled(ctx context.Context) bool {
	return ctx.Err() == context.Canceled && context.Cause(ctx) != http.ErrServerClosed
}

func (d *driver) stopReason(ctx context.Context) string {
	if ctx.Err() == nil && !d.stopped() {
		return ""
	}
	if clientCancelled(ctx) {
		return "stream cancelled by the harness"
	}
	return "runner stopped"
}

func (d *driver) stopped() bool {
	select {
	case <-d.stop:
		return true
	default:
		return false
	}
}
