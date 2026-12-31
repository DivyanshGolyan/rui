package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"runtime"
	"syscall"
)

type config struct {
	ModelURL string `json:"model_url"`
	CAFile   string `json:"ca_file"`
	Model    string `json:"model"`
	Shell    bool   `json:"-"`
	StateDir string `json:"state_dir"`
	Socket   string `json:"socket"`
	Agents   int    `json:"agents"`
}

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("rui-adapter", flag.ContinueOnError)
	flags.SetOutput(stderr)
	configPath := flags.String("config", "", "adapter configuration file")
	ruiPath := flags.String("rui", "rui", "rui binary")
	shell := flags.Bool("shell", false, "offer the shell tool for command and file workloads")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if err := serve(*configPath, *ruiPath, *shell, stdout, stderr); err != nil {
		fmt.Fprintf(stderr, "rui-adapter: %v\n", err)
		return 1
	}
	return 0
}

func loadConfig(path string) (config, error) {
	var cfg config
	data, err := os.ReadFile(path)
	if err != nil {
		return cfg, err
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		return cfg, fmt.Errorf("%s: %w", path, err)
	}
	if cfg.Agents < 1 {
		return cfg, errors.New("config: agents must be at least 1")
	}
	return cfg, nil
}

func raiseFileLimit() error {
	var limit syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_NOFILE, &limit); err != nil {
		return err
	}
	limit.Cur = limit.Max
	return syscall.Setrlimit(syscall.RLIMIT_NOFILE, &limit)
}

func cpuMicros() int64 {
	var usage syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_SELF, &usage); err != nil {
		return 0
	}
	return usage.Utime.Nano()/1000 + usage.Stime.Nano()/1000
}

func serve(configPath, ruiPath string, shell bool, stdout, stderr io.Writer) error {
	cfg, err := loadConfig(configPath)
	if err != nil {
		return err
	}
	cfg.Shell = shell
	if err := raiseFileLimit(); err != nil {
		return fmt.Errorf("raise open-file limit: %w", err)
	}
	runtime.GOMAXPROCS(1)
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGTERM, syscall.SIGINT)
	defer signal.Stop(signals)

	h, err := startHost(cfg, ruiPath, stderr)
	if err != nil {
		return err
	}
	defer h.kill()
	a := newAdapter(cfg, h)
	if err := a.listen(); err != nil {
		return h.explain(err)
	}
	defer a.close()
	fmt.Fprintln(stdout, `{"type":"ready"}`)
	go a.serveGenerator()

	select {
	case err = <-a.done:
	case <-h.exited:
		return h.explain(errors.New("host exited early"))
	case s := <-signals:
		err = fmt.Errorf("received %v", s)
	}
	cpu := cpuMicros()
	a.report(stderr, cpu)
	a.stopping.Store(true)
	stopErr := h.stop()
	if err != nil {
		return h.explain(err)
	}
	return stopErr
}
