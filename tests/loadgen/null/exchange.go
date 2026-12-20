package null

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"
)

// stallDuration is how long a stall-reader fault stops reading. It is a variable so tests can
// shorten it.
var stallDuration = 5 * time.Second

// maxEventBytes bounds one SSE line. The response.completed line carries the whole reply.
const maxEventBytes = 64 << 20

// call is a function_call item of a reply, and the same item echoed in a follow-up request.
type call struct {
	Name      string `json:"name"`
	CallID    string `json:"call_id"`
	Arguments string `json:"arguments"`
}

type streamEvent struct {
	Type     string `json:"type"`
	Response struct {
		Output []outputItem `json:"output"`
	} `json:"response"`
}

type outputItem struct {
	Type string `json:"type"`
	call
}

// exchangeCopies posts body copies times at once and waits for all of them. It returns the first
// copy's tool call, or nil when that reply is a final answer.
func exchangeCopies(ctx context.Context, cfg config, body []byte, copies int, stall bool) (*call, error) {
	results := make([]*call, copies)
	errs := make([]error, copies)
	var wg sync.WaitGroup
	for i := range copies {
		wg.Add(1)
		go func() {
			defer wg.Done()
			results[i], errs[i] = exchange(ctx, cfg, body, stall && i == 0)
		}()
	}
	wg.Wait()
	return results[0], errors.Join(errs...)
}

// exchange posts one request and reads its reply. With stall it waits before reading the body.
func exchange(ctx context.Context, cfg config, body []byte, stall bool) (*call, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, cfg.url, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := cfg.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("model answered %s", resp.Status)
	}
	if stall {
		if err := sleepCtx(ctx, stallDuration); err != nil {
			return nil, err
		}
	}
	return readReply(resp.Body)
}

// readReply reads one SSE reply to [DONE] and returns its function call, or nil for a final answer.
func readReply(r io.Reader) (*call, error) {
	sc := bufio.NewScanner(r)
	sc.Buffer(nil, maxEventBytes)
	var reply *call
	completed := false
	for sc.Scan() {
		data, ok := strings.CutPrefix(sc.Text(), "data: ")
		if !ok {
			continue
		}
		if data == "[DONE]" {
			if !completed {
				return nil, errors.New("stream ended without response.completed")
			}
			return reply, nil
		}
		var ev streamEvent
		if err := json.Unmarshal([]byte(data), &ev); err != nil {
			return nil, fmt.Errorf("decode stream event: %w", err)
		}
		if ev.Type != "response.completed" {
			continue
		}
		completed = true
		var calls []call
		for _, item := range ev.Response.Output {
			if item.Type == "function_call" {
				calls = append(calls, item.call)
			}
		}
		if len(calls) > 1 {
			return nil, errors.New("reply holds more than one function call")
		}
		if len(calls) == 1 {
			reply = &calls[0]
		}
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("read stream: %w", err)
	}
	return nil, errors.New("stream ended before [DONE]")
}
