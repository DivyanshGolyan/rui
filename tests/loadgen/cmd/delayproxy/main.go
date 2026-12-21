package main

import (
	"fmt"
	"net"
	"os"
	"runtime"
	"strconv"
	"time"
)

const usage = "usage: delayproxy LISTEN TARGET ONEWAY_US"

type chunk struct {
	at   time.Time
	data []byte
}

func main() {
	if len(os.Args) != 4 {
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	us, err := strconv.Atoi(os.Args[3])
	if err != nil || us < 0 {
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	l, err := net.Listen("tcp", os.Args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if err := serve(l, os.Args[2], time.Duration(us)*time.Microsecond); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func serve(l net.Listener, target string, oneway time.Duration) error {
	for {
		c, err := l.Accept()
		if err != nil {
			return err
		}
		go relay(c, target, oneway)
	}
}

func relay(c net.Conn, target string, oneway time.Duration) {
	s, err := net.Dial("tcp", target)
	if err != nil {
		c.Close()
		return
	}
	done := make(chan struct{})
	go func() {
		pipe(s, c, oneway)
		close(done)
	}()
	pipe(c, s, oneway)
	<-done
	c.Close()
	s.Close()
}

func pipe(dst, src net.Conn, oneway time.Duration) {
	chunks := make(chan chunk, 4096)
	go read(src, oneway, chunks)
	for ch := range chunks {
		waitUntil(ch.at)
		if _, err := dst.Write(ch.data); err != nil {
			src.Close()
			dst.Close()
			for range chunks {
			}
			return
		}
	}
	if t, ok := dst.(*net.TCPConn); ok {
		t.CloseWrite()
	}
}

const spinWindow = 200 * time.Microsecond

func waitUntil(t time.Time) {
	for {
		remaining := time.Until(t)
		if remaining <= 0 {
			return
		}
		if remaining > spinWindow {
			time.Sleep(remaining - spinWindow)
			continue
		}
		runtime.Gosched()
	}
}

func read(src net.Conn, oneway time.Duration, chunks chan<- chunk) {
	defer close(chunks)
	for {
		buf := make([]byte, 65536)
		n, err := src.Read(buf)
		if n > 0 {
			chunks <- chunk{time.Now().Add(oneway), buf[:n]}
		}
		if err != nil {
			return
		}
	}
}
