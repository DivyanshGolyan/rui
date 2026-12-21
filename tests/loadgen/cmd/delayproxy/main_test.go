package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"syscall"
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

func TestDelayProxySleepsForLongDelaysInsteadOfSpinning(t *testing.T) {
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
	go serve(proxy, echo.Addr().String(), 20*time.Millisecond)

	c, err := net.Dial("tcp", proxy.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(time.Minute))

	const trips = 20
	ping := []byte("ping")
	got := make([]byte, len(ping))
	cpuBefore := processCPU(t)
	start := time.Now()
	for i := 0; i < trips; i++ {
		if _, err := c.Write(ping); err != nil {
			t.Fatal(err)
		}
		if _, err := io.ReadFull(c, got); err != nil {
			t.Fatal(err)
		}
	}
	elapsed := time.Since(start)
	cpu := processCPU(t) - cpuBefore

	if want := trips * 40 * time.Millisecond; elapsed < want {
		t.Fatalf("%d round trips took %v, want at least %v for 20ms one way", trips, elapsed, want)
	}
	if cpu*4 >= elapsed {
		t.Fatalf("used %v CPU over %v wall, want under 25%%", cpu, elapsed)
	}
}

func processCPU(t *testing.T) time.Duration {
	t.Helper()
	var ru syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_SELF, &ru); err != nil {
		t.Fatal(err)
	}
	user := time.Duration(ru.Utime.Sec)*time.Second + time.Duration(ru.Utime.Usec)*time.Microsecond
	sys := time.Duration(ru.Stime.Sec)*time.Second + time.Duration(ru.Stime.Usec)*time.Microsecond
	return user + sys
}
