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

var stallDuration = 5 * time.Second

const maxEventBytes = 64 << 20

type call struct {
	Name      string `json:"name"`
	CallID    string `json:"call_id"`
	Arguments string `json:"arguments"`
}

type streamEvent struct {
	Type     string `json:"type"`
	Response struct {
		Output []json.RawMessage `json:"output"`
	} `json:"response"`
}

type outputItem struct {
	Type string `json:"type"`
	call
}

type reply struct {
	items []json.RawMessage
	tool  *call
}

func exchangeCopies(ctx context.Context, cfg config, body []byte, copies int, stall bool) (reply, error) {
	results := make([]reply, copies)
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

func exchange(ctx context.Context, cfg config, body []byte, stall bool) (reply, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, cfg.url, bytes.NewReader(body))
	if err != nil {
		return reply{}, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := cfg.client.Do(req)
	if err != nil {
		return reply{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return reply{}, fmt.Errorf("model answered %s", resp.Status)
	}
	if stall {
		if err := sleepCtx(ctx, stallDuration); err != nil {
			return reply{}, err
		}
	}
	return readReply(resp.Body)
}

func readReply(r io.Reader) (reply, error) {
	sc := bufio.NewScanner(r)
	sc.Buffer(nil, maxEventBytes)
	var out reply
	completed := false
	for sc.Scan() {
		data, ok := strings.CutPrefix(sc.Text(), "data: ")
		if !ok {
			continue
		}
		if data == "[DONE]" {
			if !completed {
				return reply{}, errors.New("stream ended without response.completed")
			}
			if _, err := io.Copy(io.Discard, r); err != nil {
				return reply{}, fmt.Errorf("read stream: %w", err)
			}
			return out, nil
		}
		var ev streamEvent
		if err := json.Unmarshal([]byte(data), &ev); err != nil {
			return reply{}, fmt.Errorf("decode stream event: %w", err)
		}
		if ev.Type != "response.completed" {
			continue
		}
		completed = true
		out = reply{items: ev.Response.Output}
		var calls int
		for _, raw := range ev.Response.Output {
			var item outputItem
			if err := json.Unmarshal(raw, &item); err != nil {
				return reply{}, fmt.Errorf("decode output item: %w", err)
			}
			if item.Type == "function_call" {
				calls++
				out.tool = &item.call
			}
		}
		if calls > 1 {
			return reply{}, errors.New("reply holds more than one function call")
		}
	}
	if err := sc.Err(); err != nil {
		return reply{}, fmt.Errorf("read stream: %w", err)
	}
	return reply{}, errors.New("stream ended before [DONE]")
}
