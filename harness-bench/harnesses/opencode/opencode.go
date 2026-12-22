package main

import (
	"bufio"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	stderrTail = 4096
	startWait  = 60 * time.Second
	stopWait   = 10 * time.Second
	providerID = "bench"
	plugin     = "@opencode-ai/plugin"
)

type config struct {
	ModelURL string `json:"model_url"`
	CAFile   string `json:"ca_file"`
	Model    string `json:"model"`
	WorkDir  string `json:"work_dir"`
	StateDir string `json:"state_dir"`
	Socket   string `json:"socket"`
}

func loadConfig(path string) (config, error) {
	var c config
	data, err := os.ReadFile(path)
	if err != nil {
		return c, err
	}
	if err := json.Unmarshal(data, &c); err != nil {
		return c, fmt.Errorf("%s: %w", path, err)
	}
	for _, dir := range []*string{&c.WorkDir, &c.StateDir, &c.CAFile} {
		if *dir == "" {
			continue
		}
		if *dir, err = filepath.Abs(*dir); err != nil {
			return c, err
		}
	}
	return c, nil
}

type server struct {
	cmd      *exec.Cmd
	url      string
	password string
	log      string
	gone     chan struct{}
	exit     error
}

func environment(c config, password string) ([]string, error) {
	u, err := url.Parse(c.ModelURL)
	if err != nil {
		return nil, err
	}
	noProxy := "localhost,127.0.0.1"
	if host := u.Hostname(); host != "localhost" && host != "127.0.0.1" {
		noProxy += "," + host
	}
	env := []string{
		"HOME=" + filepath.Join(c.StateDir, "home"),
		"TMPDIR=" + filepath.Join(c.StateDir, "tmp"),
		"PATH=/usr/bin:/bin", "SHELL=/bin/bash",
		"NO_PROXY=" + noProxy, "HTTPS_PROXY=http://127.0.0.1:1", "HTTP_PROXY=http://127.0.0.1:1",
		"OPENCODE_DISABLE_AUTOUPDATE=1", "OPENCODE_DISABLE_MODELS_FETCH=1",
		"OPENCODE_SERVER_PASSWORD=" + password,
	}
	if c.CAFile != "" {
		env = append(env, "NODE_EXTRA_CA_CERTS="+c.CAFile)
	}
	return env, nil
}

func version(c config, binary string, env []string) (string, error) {
	cmd := exec.Command(binary, "--version")
	cmd.Env, cmd.Dir = env, c.StateDir
	out, err := cmd.Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			err = fmt.Errorf("%w\n%s", err, exit.Stderr)
		}
		return "", fmt.Errorf("%s --version: %w", binary, err)
	}
	return strings.TrimSpace(string(out)), nil
}

func writeJSON(path string, v any) error {
	data, err := json.MarshalIndent(v, "", " ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o600)
}

func writeHome(c config, installed string) error {
	dir := filepath.Join(c.StateDir, "home", ".config", "opencode")
	if err := os.MkdirAll(filepath.Join(dir, "node_modules"), 0o700); err != nil {
		return err
	}
	dependencies := map[string]any{"dependencies": map[string]string{plugin: installed}}
	if err := writeJSON(filepath.Join(dir, "package.json"), dependencies); err != nil {
		return err
	}
	lock := map[string]any{"lockfileVersion": 3, "packages": map[string]any{"": dependencies}}
	if err := writeJSON(filepath.Join(dir, "package-lock.json"), lock); err != nil {
		return err
	}
	return writeJSON(filepath.Join(dir, "opencode.json"), map[string]any{
		"$schema":    "https://opencode.ai/config.json",
		"autoupdate": false,
		"share":      "disabled",
		"permission": "allow",
		"model":      providerID + "/" + c.Model,
		"provider": map[string]any{providerID: map[string]any{
			"npm":     "@ai-sdk/openai",
			"options": map[string]string{"baseURL": strings.TrimSuffix(c.ModelURL, "/responses"), "apiKey": "unused"},
			"models":  map[string]any{c.Model: map[string]any{}},
		}},
	})
}

func startServer(c config, binary string) (*server, error) {
	secret := make([]byte, 16)
	if _, err := rand.Read(secret); err != nil {
		return nil, err
	}
	s := &server{password: hex.EncodeToString(secret), log: filepath.Join(c.StateDir, "opencode.stderr"), gone: make(chan struct{})}
	env, err := environment(c, s.password)
	if err != nil {
		return nil, err
	}
	for _, name := range []string{"home", "tmp"} {
		if err := os.MkdirAll(filepath.Join(c.StateDir, name), 0o700); err != nil {
			return nil, err
		}
	}
	installed, err := version(c, binary, env)
	if err != nil {
		return nil, err
	}
	if err := writeHome(c, installed); err != nil {
		return nil, err
	}
	errorLog, err := os.Create(s.log)
	if err != nil {
		return nil, err
	}
	defer errorLog.Close()
	out, in, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	s.cmd = exec.Command(binary, "serve", "--hostname", "127.0.0.1", "--port", "0")
	s.cmd.Env, s.cmd.Dir, s.cmd.Stdout, s.cmd.Stderr = env, c.StateDir, in, errorLog
	s.cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL, Setpgid: true}
	err = s.cmd.Start()
	in.Close()
	if err != nil {
		out.Close()
		return nil, err
	}
	listening := make(chan string, 1)
	go func() {
		lines := bufio.NewReader(out)
		for {
			line, err := lines.ReadString('\n')
			if _, address, found := strings.Cut(line, "listening on "); found {
				listening <- strings.TrimSpace(address)
				break
			}
			if err != nil {
				break
			}
		}
		io.Copy(io.Discard, lines)
		out.Close()
	}()
	go func() {
		s.exit = s.cmd.Wait()
		close(s.gone)
	}()
	select {
	case s.url = <-listening:
		if _, _, err := net.SplitHostPort(strings.TrimPrefix(s.url, "http://")); err == nil {
			return s, nil
		}
		err = fmt.Errorf("opencode listens on %q", s.url)
	case <-s.gone:
		err = fmt.Errorf("opencode exited before listening: %v", s.exit)
	case <-time.After(startWait):
		err = errors.New("opencode did not start listening")
	}
	return nil, fmt.Errorf("%w\n%s", errors.Join(err, s.stop()), s.lastWords())
}

func (s *server) stop() error {
	select {
	case <-s.gone:
		syscall.Kill(-s.cmd.Process.Pid, syscall.SIGKILL)
		return nil
	default:
	}
	s.cmd.Process.Signal(syscall.SIGTERM)
	var err error
	select {
	case <-s.gone:
	case <-time.After(stopWait):
		err = errors.New("opencode did not stop")
	}
	syscall.Kill(-s.cmd.Process.Pid, syscall.SIGKILL)
	<-s.gone
	return err
}

func (s *server) lastWords() string {
	f, err := os.Open(s.log)
	if err != nil {
		return err.Error()
	}
	defer f.Close()
	if info, err := f.Stat(); err == nil && info.Size() > stderrTail {
		if _, err := f.Seek(-stderrTail, io.SeekEnd); err != nil {
			return err.Error()
		}
	}
	data, err := io.ReadAll(f)
	if err != nil {
		return err.Error()
	}
	return strings.TrimSpace(string(data))
}
