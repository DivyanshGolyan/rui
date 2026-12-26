package run

import (
	"crypto/sha256"
	"fmt"
	"hash"
	"net/http"
	"strings"

	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/core"
)

type auxRow struct {
	Name         string `json:"name"`
	ID           string `json:"id"`
	Method       string `json:"method"`
	Path         string `json:"path"`
	Model        string `json:"model"`
	Tools        int    `json:"tools"`
	HTTP         string `json:"http"`
	RequestBytes int    `json:"request_bytes"`
	ReceivedNs   int64  `json:"received_ns"`
}

type auxEvent struct {
	row auxRow
	aux *core.Aux
}

func describe(r *http.Request, onModelPath bool, req codec.Request, body hash.Hash) func() string {
	method, path := r.Method, r.URL.Path
	if !onModelPath {
		path = fmt.Sprintf("undeclared path sha256=%x", sha256.Sum256([]byte(path)))
	}
	return func() string {
		return fmt.Sprintf("%s %s tools %d bytes %d body sha256=%x", method, path, req.Tools, req.Bytes, body.Sum(nil))
	}
}

func (d *driver) serveAux(w http.ResponseWriter, r *http.Request, req codec.Request, aux *core.Aux, receivedNs int64) {
	id := fmt.Sprintf("aux%d", d.auxIDs.Add(1))
	row := auxRow{Name: aux.Name, ID: id, Method: r.Method, Path: r.URL.Path, Model: req.Model, Tools: req.Tools,
		HTTP: r.Proto, RequestBytes: req.Bytes, ReceivedNs: receivedNs}
	if !d.post(auxEvent{row: row, aux: aux}) {
		return
	}
	reply := codec.Reply{ResponseID: id, Model: req.Model, Text: aux.ReplyText, StreamUsage: req.StreamUsage}
	contentType, body := "application/json", []byte(nil)
	switch {
	case strings.HasSuffix(r.URL.Path, "/count_tokens"), strings.HasSuffix(r.URL.Path, "/input_tokens"):
		body = codec.JSON(map[string]int{"input_tokens": max(1, req.Bytes/4)})
	case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/models"):
		model := aux.ReplyText
		if model == "" {
			model = "model-a"
		}
		body = d.codec.Models(model)
	case r.Method != http.MethodPost:
		contentType, body = "text/plain", []byte(aux.ReplyText)
	case req.Stream:
		for _, kv := range d.codec.Header(id) {
			w.Header().Set(kv[0], kv[1])
		}
		sse := d.codec.Stream(reply)
		for k := range sse.Len() {
			body = sse.Append(body, k)
		}
		_, _ = w.Write(body)
		return
	default:
		body = d.codec.Message(reply)
	}
	w.Header().Set("content-type", contentType)
	_, _ = w.Write(body)
}

func (d *driver) auxCall(e auxEvent) {
	d.aux = append(d.aux, e.row)
	d.auxCount[e.aux.Name]++
	if limit := e.aux.MaxPerAgent * max(d.mach.Joined(), 1); d.auxCount[e.aux.Name] > limit {
		d.fail(failure{Phase: "request", Reason: fmt.Sprintf("aux %q called more than %d times, max_per_agent %d",
			e.aux.Name, limit, e.aux.MaxPerAgent)})
	}
}
