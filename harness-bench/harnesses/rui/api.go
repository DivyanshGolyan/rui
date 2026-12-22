package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"time"
)

const exchangeTimeout = 120 * time.Second

type envelope struct {
	Version string `json:"version"`
	Kind    string `json:"kind"`
	Store   string `json:"store"`
}

type configuration struct {
	Workspace      string   `json:"workspace"`
	Connection     string   `json:"connection"`
	Model          string   `json:"model"`
	Tools          []string `json:"tools"`
	PermissionMode string   `json:"permissionMode"`
	Effort         string   `json:"effort"`
}

type configureRequest struct {
	envelope
	Key           string        `json:"key"`
	Session       string        `json:"session"`
	Configuration configuration `json:"configuration"`
}

type textValue struct {
	State string `json:"state"`
	Value string `json:"value"`
}

type messageRequest struct {
	envelope
	Key     string    `json:"key"`
	Session string    `json:"session"`
	Text    textValue `json:"text"`
}

type observeRequest struct {
	envelope
	Key string `json:"key"`
}

type commandReply struct {
	Answer struct {
		Status  string `json:"status"`
		Session string `json:"session"`
	} `json:"answer"`
}

type observeReply struct {
	Observation struct {
		Status string `json:"status"`
		State  string `json:"state"`
		Code   string `json:"code"`
		Result struct {
			Code string `json:"code"`
		} `json:"result"`
	} `json:"observation"`
}

func (h *host) envelope(kind string) envelope {
	return envelope{Version: h.version, Kind: kind, Store: h.store}
}

func (h *host) post(path string, request, reply any) error {
	body, err := json.Marshal(request)
	if err != nil {
		return err
	}
	conn, err := net.DialTimeout("unix", h.socket, exchangeTimeout)
	if err != nil {
		return err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(exchangeTimeout))

	out := bytes.NewBuffer(make([]byte, 0, len(body)+200))
	out.WriteString("POST " + path + " HTTP/1.1\r\nContent-Type: application/json\r\nX-Rui-Wire-Version: " + h.version + "\r\n")
	if path == "/v1/message" {
		out.WriteString("X-Rui-Environment-Bytes: 0\r\n")
	}
	out.WriteString("Content-Length: " + strconv.Itoa(len(body)) + "\r\n\r\n")
	out.Write(body)
	if _, err := conn.Write(out.Bytes()); err != nil {
		return err
	}
	response, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	raw, err := io.ReadAll(response.Body)
	if err != nil {
		return err
	}
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("host answered %s: %.300s", response.Status, raw)
	}
	return json.Unmarshal(raw, reply)
}
