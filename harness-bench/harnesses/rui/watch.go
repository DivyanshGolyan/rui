package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"sync"
)

const maxFrame = 16 * 1024

type watchLine struct {
	conn net.Conn
	in   *bufio.Reader

	mu       sync.Mutex
	sessions []string
	sent     int
}

type serverFrame struct {
	Type    string `json:"type"`
	Session string `json:"session"`
	Code    string `json:"code"`
}

func dialLine(h *host) (*watchLine, error) {
	conn, err := net.Dial("unix", h.socket)
	if err != nil {
		return nil, err
	}
	_, err = io.WriteString(conn, "GET /v1/line HTTP/1.1\r\nHost: local\r\nConnection: Upgrade\r\nUpgrade: rui-line/1\r\n"+
		"X-Rui-Wire-Version: "+h.version+"\r\nX-Rui-Host-Instance: "+h.instance+"\r\n\r\n")
	if err != nil {
		conn.Close()
		return nil, err
	}
	in := bufio.NewReader(conn)
	response, err := http.ReadResponse(in, nil)
	if err != nil {
		conn.Close()
		return nil, err
	}
	if response.StatusCode != http.StatusSwitchingProtocols {
		conn.Close()
		return nil, fmt.Errorf("host refused the line: %s", response.Status)
	}
	return &watchLine{conn: conn, in: in}, nil
}

func (l *watchLine) add(session string) int {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.sessions = append(l.sessions, session)
	return len(l.sessions) - 1
}

func (l *watchLine) ensureWatched(slot int) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if slot < l.sent {
		return nil
	}
	body, err := json.Marshal(struct {
		Type     string   `json:"type"`
		Sessions []string `json:"sessions"`
	}{"watch", l.sessions})
	if err != nil {
		return err
	}
	frame := binary.BigEndian.AppendUint32(nil, uint32(len(body)))
	if _, err := l.conn.Write(append(frame, body...)); err != nil {
		return err
	}
	l.sent = len(l.sessions)
	return nil
}

func (l *watchLine) read(changed func(session string), resync func([]string)) error {
	var prefix [4]byte
	payload := make([]byte, maxFrame)
	for {
		if _, err := io.ReadFull(l.in, prefix[:]); err != nil {
			return err
		}
		n := binary.BigEndian.Uint32(prefix[:])
		if n == 0 || n > maxFrame {
			return fmt.Errorf("line frame of %d bytes", n)
		}
		if _, err := io.ReadFull(l.in, payload[:n]); err != nil {
			return err
		}
		var frame serverFrame
		if err := json.Unmarshal(payload[:n], &frame); err != nil {
			return fmt.Errorf("line frame: %w", err)
		}
		switch frame.Type {
		case "changed":
			changed(frame.Session)
		case "resync":
			l.mu.Lock()
			sessions := l.sessions[:l.sent]
			l.mu.Unlock()
			resync(sessions)
		case "failed":
			return fmt.Errorf("host failed the line: %s", frame.Code)
		}
	}
}
