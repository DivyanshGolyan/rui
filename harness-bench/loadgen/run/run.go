package run

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"time"

	"harnessbench/loadgen/codec"
	"harnessbench/loadgen/codec/anthropic"
	"harnessbench/loadgen/codec/chat"
	"harnessbench/loadgen/codec/responses"
	"harnessbench/loadgen/core"
)

var codecs = map[string]codec.Codec{
	"openai-responses":   responses.Codec{},
	"anthropic-messages": anthropic.Codec{},
	"openai-chat":        chat.Codec{},
}

func Main(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("loadgen run", flag.ContinueOnError)
	fs.SetOutput(stderr)
	planFlag := fs.String("plan", "", "plan directory (required)")
	harnessFlag := fs.String("harness", "", "harness profile file (required)")
	outFlag := fs.String("out", "", "output directory for the ledger (required)")
	workDir := fs.String("work-dir", "", "parent of the agent directories for ${agent_dir}")
	cpus := fs.Int("cpus", runtime.NumCPU(), "CPUs the run may use")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	if *planFlag == "" || *harnessFlag == "" || *outFlag == "" || *cpus <= 0 || fs.NArg() > 0 {
		fmt.Fprintln(stderr, "usage: loadgen run --plan DIR --harness FILE --out DIR [--cpus N] [--work-dir DIR]")
		return 2
	}
	planDir, harness, out, err := absPaths(*planFlag, *harnessFlag, *outFlag)
	if err != nil {
		fmt.Fprintf(stderr, "loadgen run: %v\n", err)
		return 2
	}
	runtime.GOMAXPROCS(*cpus)

	d, err := newDriver(planDir, harness, out, *workDir, *cpus, stdout, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "loadgen run: %v\n", err)
		say(stdout, stderr, &failedOut{
			Type:    "failed",
			failure: failure{Phase: "start", Reason: err.Error()},
			Cursors: cursorsOut{List: []cursorOut{}},
		})
		return 1
	}
	say(stdout, stderr, listeningMsg{
		Type:          "listening",
		Version:       ledgerVersion,
		URL:           d.url,
		CAFile:        d.caFile,
		PlanDigest:    d.plan.Digest,
		HarnessDigest: d.prof.Digest,
	})
	go readControl(stdin, d.post)
	return d.loop()
}

func absPaths(planDir, harness, out string) (string, string, string, error) {
	var err error
	if planDir, err = filepath.Abs(planDir); err != nil {
		return "", "", "", err
	}
	if harness, err = filepath.Abs(harness); err != nil {
		return "", "", "", err
	}
	if out, err = filepath.Abs(out); err != nil {
		return "", "", "", err
	}
	return planDir, harness, out, nil
}

func newDriver(planDir, harness, out, workDir string, cpus int, stdout, stderr io.Writer) (*driver, error) {
	plan, err := core.LoadPlan(planDir)
	if err != nil {
		return nil, err
	}
	prof, err := core.LoadProfile(harness)
	if err != nil {
		return nil, err
	}
	if workDir != "" {
		if err := plan.SetWorkDir(workDir); err != nil {
			return nil, err
		}
	}
	if err := plan.Prepare(prof); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(out, 0o755); err != nil {
		return nil, err
	}
	var cert tls.Certificate
	caFile := ""
	if prof.TLS {
		if cert, err = newCertificate(out); err != nil {
			return nil, err
		}
		caFile = filepath.Join(out, "cert.pem")
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}

	origin := "http://127.0.0.1"
	if prof.TLS {
		origin = "https://localhost"
	}
	d := &driver{
		plan:    plan,
		prof:    prof,
		codec:   codecs[prof.Wire],
		mach:    core.NewMachine(plan, prof),
		planDir: planDir,
		harness: harness,
		out:     out,
		cpus:    cpus,
		stdout:  stdout,
		stderr:  stderr,
		url:     fmt.Sprintf("%s:%d%s", origin, ln.Addr().(*net.TCPAddr).Port, prof.Route.RequestURI()),
		caFile:  caFile,
		events:  make(chan any, 256),
		stop:    make(chan struct{}),
		phase:   "idle",
		byID:    map[string]*callRow{},
		byTurn:  map[[2]int]*userRow{},

		auxCount: map[string]int{},
	}
	if plan.Header.Mode == "levels" {
		d.lv = newLevelRun(len(plan.Agents))
	}
	protocols := new(http.Protocols)
	protocols.SetHTTP1(true)
	protocols.SetHTTP2(prof.TLS && prof.HTTP2)
	requests, cancelHTTP := context.WithCancelCause(context.Background())
	d.cancelHTTP = cancelHTTP
	d.srv = &http.Server{
		BaseContext: func(net.Listener) context.Context { return requests },
		Handler:     http.HandlerFunc(d.serveCall),
		Protocols:   protocols,
		HTTP2: &http.HTTP2Config{
			MaxConcurrentStreams:          prof.MaxStreams,
			MaxReceiveBufferPerStream:     4<<20 - 1,
			MaxReceiveBufferPerConnection: 4<<20 - 1,
		},
	}
	serve := func() error { return d.srv.Serve(ln) }
	if prof.TLS {
		d.srv.TLSConfig = &tls.Config{Certificates: []tls.Certificate{cert}}
		serve = func() error { return d.srv.ServeTLS(ln, "", "") }
	}
	go func() {
		if err := serve(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			d.post(failure{Phase: "serve", Reason: err.Error()})
		}
	}()
	return d, nil
}

func (d *driver) shutdown() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := d.srv.Shutdown(ctx); err != nil {
		d.cancelHTTP(http.ErrServerClosed)
		_ = d.srv.Close()
	}
	d.handlers.Lock()
	d.handlers.Unlock()
}
