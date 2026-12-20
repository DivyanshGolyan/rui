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

	"rui/tests/loadgen/clock"
)

// ruiClients is the most Host requests in flight at once, configure and message together.
const ruiClients = 32

// ruiTimeout bounds one Host request, from dial to the end of its answer.
const ruiTimeout = 120 * time.Second

// ruiExcerpt is how much of a refused answer's body an error quotes.
const ruiExcerpt = 200

// RuiConfig says how to reach a Rui Host over its unix socket.
type RuiConfig struct {
	Socket        string          `json:"socket"`        // the Host's unix socket path
	Store         string          `json:"store"`         // store identity string
	WireVersion   string          `json:"wire_version"`  // sent in the header and body of every request
	Configuration json.RawMessage `json:"configuration"` // sent as-is in every configure request
}

// rui is the Client for the Rui Host. Every request has its own connection.
type rui struct {
	cfg   RuiConfig
	slots chan struct{}

	mu       sync.Mutex
	sessions []string // the session of each agent, set by Prepare
}

// NewRui returns the Client that sends users' messages to a Rui Host.
func NewRui(cfg RuiConfig) Client {
	return &rui{cfg: cfg, slots: make(chan struct{}, ruiClients)}
}

// hostBody is the part every Host request body has.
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

// hostReply is the Host's answer to one request.
type hostReply struct {
	Answer struct {
		Status  string `json:"status"`
		Session string `json:"session"`
	} `json:"answer"`
}

// Prepare configures agents 0 to agents-1, keeping each agent's session. The
// first failure stops the configures not yet sent and is returned.
func (r *rui) Prepare(agents int) error {
	sessions := make([]string, agents)
	var (
		mu    sync.Mutex
		wg    sync.WaitGroup
		first error
	)
	for i := range agents {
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
			sessions[i] = session
		}()
	}
	wg.Wait()
	if first != nil {
		return first
	}
	r.mu.Lock()
	r.sessions = sessions
	r.mu.Unlock()
	return nil
}

// Submit sends one user message. It never blocks the caller: the request waits
// for a free slot on its own goroutine.
func (r *rui) Submit(agent, turn int, text string, done func(Outcome)) {
	go func() {
		done(r.submit(agent, turn, text))
	}()
}

// Close does nothing: no connection is kept open between requests.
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

func (r *rui) submit(agent, turn int, text string) Outcome {
	o := Outcome{Agent: agent, Turn: turn}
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

// exchange holds one request slot while it sends one request on a new
// connection and reads its answer. It returns the answer, and the time just
// before the connection was dialled. A non-200 status, or an answer whose
// status is not "accepted", is an error.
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

// requestHead is the request line and headers of one Host request.
func (r *rui) requestHead(kind string, bodyLen int) string {
	head := "POST /v1/" + kind + " HTTP/1.1\r\n" +
		"Content-Type: application/json\r\n" +
		"X-Rui-Wire-Version: " + r.cfg.WireVersion + "\r\n"
	if kind == "message" {
		head += "X-Rui-Environment-Bytes: 0\r\n"
	}
	return head + "Content-Length: " + strconv.Itoa(bodyLen) + "\r\n\r\n"
}

// answerError reports a refused answer with its status and the start of its body.
func answerError(status string, body []byte) error {
	if len(body) > ruiExcerpt {
		body = body[:ruiExcerpt]
	}
	return fmt.Errorf("host answered %s: %s", status, body)
}
