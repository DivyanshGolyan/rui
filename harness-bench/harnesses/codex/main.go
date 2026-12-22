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
	"path/filepath"
	"runtime"
	"syscall"
	"time"
)

const stopWait = 10 * time.Second

func main() {
	if err := run(os.Args[1:], os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "codex-adapter:", err)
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

func run(args []string, stdout io.Writer) error {
	flags := flag.NewFlagSet("codex-adapter", flag.ContinueOnError)
	configPath := flags.String("config", "", "adapter config file")
	codex := flags.String("codex", "codex", "codex binary")
	catalogPath := flags.String("catalog", "", "models.json; the binary's bundled catalog if empty")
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
	// Linux: Pdeathsig fires when the thread that started the child exits, not the process.
	runtime.LockOSThread()
	s, err := startServer(c, *codex, *catalogPath)
	if err != nil {
		return err
	}
	a := newAdapter(c.WorkDir, s.stdin)
	serverGone := make(chan struct{})
	go func() {
		defer close(serverGone)
		a.readServer(s.stdout)
	}()

	finished := make(chan error, 1)
	go func() { finished <- serve(a, c.Socket, stdout) }()

	select {
	case err = <-finished:
	case err = <-a.fatal:
	case <-serverGone:
		err = errors.New("app server closed its output")
		select {
		case err = <-a.fatal:
		default:
		}
	}
	s.stdin.Close()
	select {
	case <-serverGone:
	case <-time.After(stopWait):
		s.cmd.Process.Kill()
		<-serverGone
		err = errors.Join(err, errors.New("app server did not stop"))
	}
	if werr := s.cmd.Wait(); werr != nil {
		err = errors.Join(err, fmt.Errorf("app server: %w", werr))
	}
	if err != nil {
		return fmt.Errorf("%w\nlast app server stderr (%s):\n%s", err, filepath.Base(s.log), s.lastWords())
	}
	return nil
}

func serve(a *adapter, socket string, stdout io.Writer) error {
	if err := a.initialize(); err != nil {
		return err
	}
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
			return fmt.Errorf("generator socket: %w", err)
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
