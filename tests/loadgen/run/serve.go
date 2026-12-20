package run

import (
	"context"
	"net/http"
	"time"

	"rui/tests/loadgen/clock"
	"rui/tests/loadgen/codec/responses"
	"rui/tests/loadgen/core"
)

// serveCall handles one model call from the harness. It hands the request to the
// driver, waits for the machine's reply, then streams the events on their due times.
func (d *driver) serveCall(w http.ResponseWriter, r *http.Request) {
	headersNs := clock.Now()
	if r.Method != http.MethodPost || r.URL.Path != d.prof.Route {
		d.post(failEvent{f: failure{Phase: "request", Reason: "undeclared call " + r.Method + " " + r.URL.Path}})
		http.NotFound(w, r)
		return
	}
	ev, err := responses.Scan(r.Body)
	receivedNs := clock.Now()
	if err != nil {
		d.post(failEvent{f: failure{Phase: "request", Reason: "request body: " + err.Error()}})
		http.Error(w, "bad request body", http.StatusBadRequest)
		return
	}
	answer := make(chan core.Reply, 1)
	if !d.post(requestEvent{req: core.Request{Ev: coreEvidence(ev), Now: receivedNs}, answer: answer}) {
		return
	}
	var rep core.Reply
	select {
	case rep = <-answer:
	case <-d.stop:
		return
	}
	gotNs := clock.Now()

	sse := responses.NewStream(responses.Reply{
		ResponseID: rep.ResponseID,
		Text:       responses.Text(d.plan.Header.ReplyLine, rep.Step.ReplyBytes),
		ToolName:   rep.ToolName,
		Arguments:  rep.Arguments,
	})
	n := sse.Len()
	t := timing{
		RequestBytes: ev.Bytes,
		HTTP:         r.Proto,
		HeadersNs:    headersNs,
		ReceivedNs:   receivedNs,
		FirstDueNs:   dueAt(receivedNs, rep.Step, n, 0),
		DueNs:        dueAt(receivedNs, rep.Step, n, n-1),
	}
	for _, kv := range responses.Header(rep.ResponseID) {
		w.Header().Set(kv[0], kv[1])
	}
	w.WriteHeader(http.StatusOK)
	term := d.stream(r.Context(), w, rep.ResponseID, sse, receivedNs, rep.Step, &t)
	d.post(replyDone{id: rep.ResponseID, t: t, dispatchNs: gotNs - receivedNs, ev: term})
}

// coreEvidence copies the scanned request into the machine's evidence type.
func coreEvidence(e responses.Evidence) core.Evidence {
	out := core.Evidence{UserText: e.UserText, Bytes: e.Bytes}
	for _, r := range e.Results {
		out.Results = append(out.Results, core.Result{CallID: r.CallID, Output: r.Output})
	}
	return out
}

// dueAt gives event k of n its due time, from the step's timing (contract section 1).
func dueAt(recv int64, s core.Step, n, k int) int64 {
	switch {
	case s.HasFinish && n == 1:
		return recv + s.FinishNs
	case s.HasFinish:
		return recv + s.FirstNs + int64(k)*(s.FinishNs-s.FirstNs)/int64(n-1)
	case s.EventsPerS > 0:
		return recv + s.FirstNs + int64(float64(k)*1e9/s.EventsPerS)
	default:
		return recv + s.FirstNs
	}
}

// stream writes each event at its due time. Events that are due together, or that
// are already overdue when the stream wakes, share one write and one flush. Each
// event is built only when its batch goes out. It returns the machine event that
// ends the reply: Sent when every byte went out, else Lost.
func (d *driver) stream(ctx context.Context, w http.ResponseWriter, id string, sse responses.Stream, recv int64, step core.Step, t *timing) core.Event {
	rc := http.NewResponseController(w)
	timer := time.NewTimer(0)
	defer timer.Stop()
	n := sse.Len()
	argsIdx := sse.ArgsIndex()
	var buf []byte
	var prevEnd int64
	for k := 0; k < n; {
		due := dueAt(recv, step, n, k)
		if reason := d.waitUntil(ctx, timer, due); reason != "" {
			return core.Lost{ResponseID: id, Reason: reason}
		}
		now := clock.Now()
		end := k + 1
		for end < n && dueAt(recv, step, n, end) <= now {
			end++
		}
		buf = buf[:0]
		for j := k; j < end; j++ {
			buf = sse.Append(buf, j)
		}
		if argsIdx >= k && argsIdx < end && !d.post(core.ArgsWriting{ResponseID: id, Now: clock.Now()}) {
			return core.Lost{ResponseID: id, Reason: "runner stopped"}
		}
		begin := clock.Now()
		if k == 0 {
			t.FirstNs = begin
		}
		from := due
		if k > 0 && prevEnd > from {
			from = prevEnd
		}
		if late := begin - from; late > t.SelfLateNs {
			t.SelfLateNs = late
		}
		if _, err := w.Write(buf); err != nil {
			return core.Lost{ResponseID: id, Reason: lostReason(ctx, err)}
		}
		t.ReplyBytes += len(buf)
		if err := rc.Flush(); err != nil {
			return core.Lost{ResponseID: id, Reason: lostReason(ctx, err)}
		}
		done := clock.Now()
		t.BlockedNs += done - begin
		prevEnd = done
		k = end
	}
	t.SentNs = prevEnd
	return core.Sent{ResponseID: id, Now: prevEnd}
}

// waitUntil sleeps on timer until the clock reaches at. It returns why the stream must
// stop early, or "" when the event may be written.
func (d *driver) waitUntil(ctx context.Context, timer *time.Timer, at int64) string {
	if wait := at - clock.Now(); wait > 0 {
		timer.Reset(time.Duration(wait))
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return "stream cancelled by the harness"
		case <-d.stop:
			timer.Stop()
			return "runner stopped"
		}
	}
	if ctx.Err() != nil {
		return "stream cancelled by the harness"
	}
	select {
	case <-d.stop:
		return "runner stopped"
	default:
		return ""
	}
}

func lostReason(ctx context.Context, err error) string {
	if ctx.Err() != nil {
		return "stream cancelled by the harness"
	}
	return err.Error()
}
