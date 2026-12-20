// Package run implements `loadgen run`. It plays the model provider for one
// harness: it takes user messages from the users line protocol, serves
// Responses-style HTTP/2 model calls over TLS on scripted timing, and writes the
// ledger (calls.ndjson, users.ndjson, run.json) to the output directory.
// The runner drives it over stdin and stdout with NDJSON control messages.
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

	"rui/tests/loadgen/core"
)

// Main runs `loadgen run` with args (the arguments after the subcommand) and
// returns the exit status: 0 for a sealed valid run, 1 for a failed run, 2 for usage.
func Main(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("loadgen run", flag.ContinueOnError)
	fs.SetOutput(stderr)
	planFlag := fs.String("plan", "", "plan directory (required)")
	harnessFlag := fs.String("harness", "", "harness profile file (required)")
	outFlag := fs.String("out", "", "output directory for the ledger (required)")
	cpus := fs.Int("cpus", runtime.NumCPU(), "CPUs the run may use")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	if *planFlag == "" || *harnessFlag == "" || *outFlag == "" || *cpus <= 0 || fs.NArg() > 0 {
		fmt.Fprintln(stderr, "usage: loadgen run --plan DIR --harness FILE --out DIR [--cpus N]")
		return 2
	}
	planDir, harness, out, err := absPaths(*planFlag, *harnessFlag, *outFlag)
	if err != nil {
		fmt.Fprintf(stderr, "loadgen run: %v\n", err)
		return 2
	}
	runtime.GOMAXPROCS(*cpus)

	d, err := newDriver(planDir, harness, out, *cpus, stdout, stderr)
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
		URL:           d.url,
		CAFile:        d.caFile,
		PlanDigest:    d.plan.Digest,
		HarnessDigest: d.prof.Digest,
	})
	go readControl(stdin, d.post)
	code := d.loop()
	d.shutdown()
	return code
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

// newDriver loads the plan and harness, prepares the output directory and
// certificate, and starts the TLS server on a loopback port.
func newDriver(planDir, harness, out string, cpus int, stdout, stderr io.Writer) (*driver, error) {
	plan, err := core.LoadPlan(planDir)
	if err != nil {
		return nil, err
	}
	prof, err := core.LoadProfile(harness)
	if err != nil {
		return nil, err
	}
	if err := plan.Check(prof); err != nil {
		return nil, err
	}
	if !prof.TLS || !prof.HTTP2 {
		return nil, errors.New("harness must use tls and http2")
	}
	if err := os.MkdirAll(out, 0o755); err != nil {
		return nil, err
	}
	cert, err := newCertificate(out)
	if err != nil {
		return nil, err
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}

	d := &driver{
		plan:    plan,
		prof:    prof,
		mach:    core.NewMachine(plan, prof),
		planDir: planDir,
		harness: harness,
		out:     out,
		cpus:    cpus,
		stdout:  stdout,
		stderr:  stderr,
		url:     fmt.Sprintf("https://localhost:%d%s", ln.Addr().(*net.TCPAddr).Port, prof.Route),
		caFile:  filepath.Join(out, "cert.pem"),
		events:  make(chan any, 256),
		stop:    make(chan struct{}),
		result:  -1,
		phase:   "idle",
		byID:    map[string]*callRow{},
	}
	d.srv = &http.Server{
		Handler: http.HandlerFunc(d.serveCall),
		TLSConfig: &tls.Config{
			Certificates: []tls.Certificate{cert},
			NextProtos:   []string{"h2"},
		},
		HTTP2: &http.HTTP2Config{
			MaxConcurrentStreams:          prof.MaxStreams,
			MaxReceiveBufferPerStream:     4<<20 - 1,
			MaxReceiveBufferPerConnection: 4<<20 - 1,
		},
	}
	go func() {
		if err := d.srv.ServeTLS(ln, "", ""); err != nil && !errors.Is(err, http.ErrServerClosed) {
			d.post(failEvent{f: failure{Phase: "serve", Reason: err.Error()}})
		}
	}()
	return d, nil
}

// shutdown closes the listener and waits briefly for open calls to finish.
func (d *driver) shutdown() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := d.srv.Shutdown(ctx); err != nil {
		_ = d.srv.Close()
	}
}
