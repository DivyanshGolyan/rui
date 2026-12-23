package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"runtime"
	"syscall"
	"time"
)

const stopWait = 10 * time.Second

func main() {
	if err := run(os.Args[1:], os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "fx-adapter:", err)
		os.Exit(1)
	}
}

func raiseFileLimit() error {
	var limit syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_NOFILE, &limit); err != nil {
		return err
	}
	limit.Cur = limit.Max
	return syscall.Setrlimit(syscall.RLIMIT_NOFILE, &limit)
}

func starter() (start func(func() error) error) {
	calls := make(chan func())
	go func() {
		runtime.LockOSThread()
		for call := range calls {
			call()
		}
	}()
	return func(f func() error) error {
		done := make(chan error, 1)
		calls <- func() { done <- f() }
		return <-done
	}
}

func run(args []string, stdout io.Writer) error {
	flags := flag.NewFlagSet("fx-adapter", flag.ContinueOnError)
	configPath := flags.String("config", "", "adapter config file")
	fx := flags.String("fx", "fx", "fx binary")
	if err := flags.Parse(args); err != nil {
		return err
	}
	c, err := loadConfig(*configPath)
	if err != nil {
		return err
	}
	if err := raiseFileLimit(); err != nil {
		return fmt.Errorf("raise open-file limit: %w", err)
	}
	env, err := writeHome(c)
	if err != nil {
		return err
	}
	a := newAdapter(c.WorkDir, processes(c, *fx, env, starter()))
	defer a.stop()

	finished := make(chan error, 1)
	go func() { finished <- serve(a, c.Socket, stdout) }()
	select {
	case err = <-finished:
		if err == nil {
			err = a.drain()
		}
	case err = <-a.fatal:
	}
	return err
}

func serve(a *adapter, socket string, stdout io.Writer) error {
	listener, err := net.Listen("unix", socket)
	if err != nil {
		return err
	}
	defer listener.Close()
	if _, err := fmt.Fprintln(stdout, `{"type":"ready"}`); err != nil {
		return err
	}
	conn, err := listener.Accept()
	if err != nil {
		return err
	}
	a.attach(conn)
	lines := bufio.NewReader(conn)
	for {
		line, err := lines.ReadBytes('\n')
		if err != nil {
			return errors.Join(errors.New("generator socket"), err)
		}
		var m request
		if err := json.Unmarshal(line, &m); err != nil {
			return fmt.Errorf("generator sent a bad line: %w", err)
		}
		done, err := a.handle(m)
		if done || err != nil {
			return err
		}
	}
}
