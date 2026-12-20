// Package null is the perfect fake harness of loadgen (contract section 7). It takes the line
// protocol of one generator connection, sends each submitted turn to the model under test and
// plays the tool calls back. It does nothing else.
package null

import (
	"crypto/tls"
	"crypto/x509"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"sync"
)

// fillerLine is repeated to make the developer text of every request.
const fillerLine = "Rui preamble filler text for load measurement. "

const (
	ready = `{"type":"ready"}`
	usage = "usage: loadgen null --socket PATH --url URL --ca FILE [--preamble-bytes N] [--fault NAME[=AGENT]]"
)

type options struct {
	socket, url, ca string
	preambleBytes   int
	fault           fault
}

// config is what every turn of a connection shares.
type config struct {
	url      string
	client   *http.Client
	preamble string
	fault    fault
	stderr   io.Writer
}

// Main runs loadgen null with the arguments after "null" and returns the exit code.
func Main(args []string, stdout, stderr io.Writer) int {
	o, err := parseArgs(args)
	if err != nil {
		fmt.Fprintf(stderr, "loadgen null: %v\n%s\n", err, usage)
		return 2
	}
	if err := run(o, stdout, stderr); err != nil {
		fmt.Fprintf(stderr, "loadgen null: %v\n", err)
		return 1
	}
	return 0
}

func parseArgs(args []string) (options, error) {
	var o options
	var faultText string
	fs := flag.NewFlagSet("loadgen null", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.StringVar(&o.socket, "socket", "", "unix socket to listen on")
	fs.StringVar(&o.url, "url", "", "model URL, HTTP/2 over TLS")
	fs.StringVar(&o.ca, "ca", "", "PEM file of the CA that signs the model certificate")
	fs.IntVar(&o.preambleBytes, "preamble-bytes", 50000, "developer text bytes in each request")
	fs.StringVar(&faultText, "fault", "", "test fault: skip-result-id, early-result, retry, stall-reader=AGENT, drop-agent=AGENT")
	if err := fs.Parse(args); err != nil {
		return options{}, err
	}
	if fs.NArg() > 0 {
		return options{}, fmt.Errorf("unexpected argument %q", fs.Arg(0))
	}
	required := []struct{ flag, value string }{{"--socket", o.socket}, {"--url", o.url}, {"--ca", o.ca}}
	for _, r := range required {
		if r.value == "" {
			return options{}, fmt.Errorf("%s is required", r.flag)
		}
	}
	if o.preambleBytes < 0 {
		return options{}, fmt.Errorf("--preamble-bytes is %d, want 0 or more", o.preambleBytes)
	}
	f, err := parseFault(faultText)
	if err != nil {
		return options{}, err
	}
	o.fault = f
	return o, nil
}

// run listens on the socket, announces it, and serves the one connection that comes.
func run(o options, stdout, stderr io.Writer) error {
	client, err := newClient(o.ca)
	if err != nil {
		return err
	}
	ln, err := net.Listen("unix", o.socket)
	if err != nil {
		return err
	}
	defer ln.Close()
	if _, err := fmt.Fprintln(stdout, ready); err != nil {
		return err
	}
	conn, err := ln.Accept()
	if err != nil {
		return err
	}
	defer conn.Close()
	return serve(conn, config{
		url:      o.url,
		client:   client,
		preamble: fillerText(o.preambleBytes),
		fault:    o.fault,
		stderr:   &lockedWriter{w: stderr},
	})
}

// newClient returns the one client every turn shares. Go opens more connections when the
// server's stream limit is reached.
func newClient(caFile string) (*http.Client, error) {
	pemData, err := os.ReadFile(caFile)
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pemData) {
		return nil, fmt.Errorf("no certificate in %s", caFile)
	}
	return &http.Client{Transport: &http.Transport{
		ForceAttemptHTTP2: true,
		TLSClientConfig:   &tls.Config{RootCAs: pool},
	}}, nil
}

// lockedWriter lets the turn goroutines share stderr.
type lockedWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (l *lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(p)
}
