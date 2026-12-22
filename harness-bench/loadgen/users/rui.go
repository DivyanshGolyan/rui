package users

import (
	"bufio"
	"encoding/json"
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
	cfg   RuiConfig
	slots chan struct{}

	mu       sync.Mutex
	sessions []string
}

func NewRui(cfg RuiConfig) Client {
	return &rui{cfg: cfg, slots: make(chan struct{}, ruiClients)}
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

func (r *rui) Open(from, to int) error {
	sessions := make([]string, to-from)
	var (
		mu    sync.Mutex
		wg    sync.WaitGroup
		first error
	)
	for i := from; i < to; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			mu.Lock()
			stopped := first != nil
			mu.Unlock()
			if stopped {
				return
			}
			session, err := r.configure(i)
			mu.Lock()
			defer mu.Unlock()
			if err != nil {
				if first == nil {
					first = err
				}
				return
			}
			sessions[i-from] = session
		}()
	}
	wg.Wait()
	if first != nil {
		return first
	}
	r.mu.Lock()
	r.sessions = append(r.sessions[:from], sessions...)
	r.mu.Unlock()
	return nil
}

func (r *rui) Submit(agent, turn int, text string, done func(Outcome)) {
	ready := clock.Now()
	go func() {
		done(r.submit(agent, turn, text, ready))
	}()
}

func (r *rui) Close() error {
	return nil
}

func (r *rui) configure(agent int) (string, error) {
	body := configureBody{
		hostBody:      r.header("configure"),
		Key:           fmt.Sprintf("c%d", agent),
		Configuration: r.cfg.Configuration,
	}
	reply, _, err := r.exchange("configure", body)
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
		_, o.SubmittedNs, err = r.exchange("message", body)
		o.AcceptedNs = clock.Now()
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

func (r *rui) exchange(kind string, body any) (hostReply, int64, error) {
	payload, err := json.Marshal(body)
	if err != nil {
		return hostReply{}, 0, err
	}

	r.slots <- struct{}{}
	defer func() { <-r.slots }()

	sent := clock.Now()
	conn, err := net.DialTimeout("unix", r.cfg.Socket, ruiTimeout)
	if err != nil {
		return hostReply{}, sent, fmt.Errorf("dial host: %w", err)
	}
	defer conn.Close()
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
	var reply hostReply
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
