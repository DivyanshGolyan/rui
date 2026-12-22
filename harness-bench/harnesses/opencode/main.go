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
)

func main() {
	if err := run(os.Args[1:], os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "opencode-adapter:", err)
		os.Exit(1)
	}
}

func run(args []string, stdout io.Writer) error {
	flags := flag.NewFlagSet("opencode-adapter", flag.ContinueOnError)
	configPath := flags.String("config", "", "adapter config file")
	binary := flags.String("opencode", "opencode", "opencode binary")
	shared := flags.Bool("shared-project", false, "open all sessions in the work directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	c, err := loadConfig(*configPath)
	if err != nil {
		return err
	}
	// Linux: Pdeathsig fires when the thread that started the child exits, not the process.
	runtime.LockOSThread()
	s, err := startServer(c, *binary)
	if err != nil {
		return err
	}
	err = serve(c, s, stdout, *shared)
	err = errors.Join(err, s.stop())
	if err != nil {
		return fmt.Errorf("%w\nlast opencode stderr (%s):\n%s", err, filepath.Base(s.log), s.lastWords())
	}
	return nil
}

func serve(c config, s *server, stdout io.Writer, shared bool) error {
	a := newAdapter(c.WorkDir, s.url, s.password, shared)
	events, err := a.subscribe()
	if err != nil {
		return err
	}
	defer events.Close()
	go a.readEvents(events)

	listener, err := net.Listen("unix", c.Socket)
	if err != nil {
		return err
	}
	defer listener.Close()
	if _, err := fmt.Fprintln(stdout, `{"type":"ready"}`); err != nil {
		return err
	}
	finished := make(chan error, 1)
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			finished <- err
			return
		}
		a.attach(conn)
		finished <- a.readUsers(conn)
	}()
	select {
	case err := <-finished:
		return err
	case err := <-a.fatal:
		return err
	case <-s.gone:
		return errors.New("opencode exited")
	}
}

func (a *adapter) readUsers(r io.Reader) error {
	lines := bufio.NewReader(r)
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
