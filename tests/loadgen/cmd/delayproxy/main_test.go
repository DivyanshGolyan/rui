package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"testing"
	"time"
)

func TestDelayProxyEchoesWithLatencyInOrder(t *testing.T) {
	echo, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		for {
			c, err := echo.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				io.Copy(c, c)
			}()
		}
	}()

	proxy, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	go serve(proxy, echo.Addr().String(), 2000*time.Microsecond)

	c, err := net.Dial("tcp", proxy.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	ping := []byte("ping")
	start := time.Now()
	if _, err := c.Write(ping); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(ping))
	if _, err := io.ReadFull(c, got); err != nil {
		t.Fatal(err)
	}
	if rtt := time.Since(start); rtt < 4*time.Millisecond {
		t.Fatalf("round trip %v, want at least 4ms for 2000us one way", rtt)
	}
	if !bytes.Equal(got, ping) {
		t.Fatalf("got %q, want %q", got, ping)
	}

	const words = 1 << 17
	want := make([]byte, 4*words)
	for i := 0; i < words; i++ {
		binary.BigEndian.PutUint32(want[4*i:], uint32(i))
	}
	go func() {
		c.Write(want)
	}()
	back := make([]byte, len(want))
	if _, err := io.ReadFull(c, back); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(back, want) {
		for i := 0; i < words; i++ {
			if v := binary.BigEndian.Uint32(back[4*i:]); v != uint32(i) {
				t.Fatalf("word %d = %d, want %d: bytes out of order", i, v, i)
			}
		}
		t.Fatal("payload differs from input")
	}
}
