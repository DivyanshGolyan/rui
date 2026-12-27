package users

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"sync"
	"time"

	"harnessbench/loadgen/clock"
)

const ruiClients = 32

const ruiTimeout = 120 * time.Second

const ruiExcerpt = 200

type RuiConfig struct {
	Socket        string          `json:"socket"`
	Store         string          `json:"store"`
	WireVersion   string          `json:"wire_version"`
	Configuration json.RawMessage `json:"configuration"`
}

type rui struct {
	cfg    RuiConfig
	ctx    context.Context
	cancel context.CancelFunc

	mu       sync.Mutex
	sessions []string
	queue    []func()
	workers  int
	idle     *sync.Cond
}

func NewRui(cfg RuiConfig) Client {
	ctx, cancel := context.WithCancel(context.Background())
	r := &rui{cfg: cfg, ctx: ctx, cancel: cancel}
	r.idle = sync.NewCond(&r.mu)
	return r
}

type hostBody struct {
	Version string `json:"version"`
	Kind    string `json:"kind"`
	Store   string `json:"store"`
}

type configureBody struct {
	hostBody
	Key           string          `json:"key"`
	Session       string          `json:"session"`
	Configuration json.RawMessage `json:"configuration"`
}

type messageBody struct {
	hostBody
	Key     string   `json:"key"`
	Session string   `json:"session"`
	Text    hostText `json:"text"`
}

type hostText struct {
	State string `json:"state"`
	Value string `json:"value"`
}

type hostReply struct {
	Answer struct {
		Status  string `json:"status"`
		Session string `json:"session"`
	} `json:"answer"`
}

func (r *rui) schedule(job func()) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.ctx.Err() != nil {
		return false
	}
	if r.workers == ruiClients {
		r.queue = append(r.queue, job)
		return true
	}
	r.workers++
	go func() {
		for job != nil {
			job()
			job = r.next()
		}
	}()
	return true
}

func (r *rui) next() func() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.queue) == 0 {
		r.queue = nil
		r.workers--
		if r.workers == 0 {
			r.idle.Broadcast()
		}
		return nil
	}
	job := r.queue[0]
	r.queue[0] = nil
	r.queue = r.queue[1:]
	return job
}

func (r *rui) Open(from, to int) error {
	ctx, cancel := context.WithCancel(r.ctx)
	defer cancel()
	sessions := make([]string, to-from)
	var mu sync.Mutex
	var wg sync.WaitGroup
	var first error
	next := from
	configure := func() {
		defer wg.Done()
		for {
			mu.Lock()
			if first != nil || next == to {
				mu.Unlock()
				return
			}
			agent := next
			next++
			mu.Unlock()
			session, err := r.configure(ctx, agent)
			if err != nil {
				mu.Lock()
				if first == nil {
					first = err
					cancel()
				}
				mu.Unlock()
				return
			}
			sessions[agent-from] = session
		}
	}
	for range min(len(sessions), ruiClients) {
		wg.Add(1)
		if !r.schedule(configure) {
			wg.Done()
			break
		}
	}
	wg.Wait()
	if first != nil {
		return first
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if err := r.ctx.Err(); err != nil {
		return err
	}
	r.sessions = append(r.sessions[:from], sessions...)
	return nil
}

func (r *rui) Submit(agent, turn int, text string, done func(Outcome)) {
	ready := clock.Now()
	if !r.schedule(func() { done(r.submit(agent, turn, text, ready)) }) {
		done(Outcome{Agent: agent, Turn: turn, ReadyNs: ready, Err: errClosed.Error()})
	}
}

func (r *rui) Close() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.cancel()
	for r.workers > 0 {
		r.idle.Wait()
	}
	return nil
}

func (r *rui) configure(ctx context.Context, agent int) (string, error) {
	body := configureBody{
		hostBody:      r.header("configure"),
		Key:           fmt.Sprintf("c%d", agent),
		Configuration: r.cfg.Configuration,
	}
	reply, _, err := r.exchange(ctx, "configure", body)
	if err != nil {
		return "", fmt.Errorf("configure agent %d: %w", agent, err)
	}
	if reply.Answer.Session == "" {
		return "", fmt.Errorf("configure agent %d: host answered no session", agent)
	}
	return reply.Answer.Session, nil
}

func (r *rui) submit(agent, turn int, text string, ready int64) Outcome {
	o := Outcome{Agent: agent, Turn: turn, ReadyNs: ready}
	session, err := r.session(agent)
	if err == nil {
		body := messageBody{
			hostBody: r.header("message"),
			Key:      fmt.Sprintf("m%d-%d", agent, turn),
			Session:  session,
			Text:     hostText{State: "value", Value: text},
		}
		_, o.SubmittedNs, err = r.exchange(r.ctx, "message", body)
		if err == nil {
			o.AcceptedNs = clock.Now()
		}
	}
	if err != nil {
		o.Err = fmt.Sprintf("message agent %d turn %d: %v", agent, turn, err)
	}
	return o
}

func (r *rui) session(agent int) (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if agent < 0 || agent >= len(r.sessions) {
		return "", fmt.Errorf("agent %d was not prepared", agent)
	}
	return r.sessions[agent], nil
}

func (r *rui) header(kind string) hostBody {
	return hostBody{Version: r.cfg.WireVersion, Kind: kind, Store: r.cfg.Store}
}

func (r *rui) exchange(ctx context.Context, kind string, body any) (reply hostReply, sent int64, err error) {
	if err := ctx.Err(); err != nil {
		return hostReply{}, 0, err
	}
	payload, err := json.Marshal(body)
	if err != nil {
		return hostReply{}, 0, err
	}

	if err := ctx.Err(); err != nil {
		return hostReply{}, 0, err
	}
	sent = clock.Now()
	dialer := net.Dialer{Timeout: ruiTimeout}
	conn, err := dialer.DialContext(ctx, "unix", r.cfg.Socket)
	if err != nil {
		return hostReply{}, sent, fmt.Errorf("dial host: %w", err)
	}
	closeConn := sync.OnceValue(conn.Close)
	stop := context.AfterFunc(ctx, func() { closeConn() })
	defer func() {
		stop()
		err = errors.Join(err, closeConn())
	}()
	if err := conn.SetDeadline(time.Now().Add(ruiTimeout)); err != nil {
		return hostReply{}, sent, err
	}
	if _, err := conn.Write(append([]byte(r.requestHead(kind, len(payload))), payload...)); err != nil {
		return hostReply{}, sent, fmt.Errorf("send %s: %w", kind, err)
	}

	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		return hostReply{}, sent, fmt.Errorf("read %s answer: %w", kind, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return hostReply{}, sent, fmt.Errorf("read %s answer body: %w", kind, err)
	}
	if resp.StatusCode != http.StatusOK {
		return hostReply{}, sent, answerError(resp.Status, raw)
	}
	if err := json.Unmarshal(raw, &reply); err != nil {
		return hostReply{}, sent, answerError(resp.Status, raw)
	}
	if reply.Answer.Status != "accepted" {
		return hostReply{}, sent, answerError(resp.Status, raw)
	}
	return reply, sent, nil
}

func (r *rui) requestHead(kind string, bodyLen int) string {
	head := "POST /v1/" + kind + " HTTP/1.1\r\n" +
		"Content-Type: application/json\r\n" +
		"X-Rui-Wire-Version: " + r.cfg.WireVersion + "\r\n"
	if kind == "message" {
		head += "X-Rui-Environment-Bytes: 0\r\n"
	}
	return head + "Content-Length: " + strconv.Itoa(bodyLen) + "\r\n\r\n"
}

func answerError(status string, body []byte) error {
	if len(body) > ruiExcerpt {
		body = body[:ruiExcerpt]
	}
	return fmt.Errorf("host answered %s: %s", status, body)
}
