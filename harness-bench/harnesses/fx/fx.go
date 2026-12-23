package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
)

const provider = "localbench"

const stderrTail = 4096

type config struct {
	ModelURL string `json:"model_url"`
	CAFile   string `json:"ca_file"`
	Model    string `json:"model"`
	WorkDir  string `json:"work_dir"`
	StateDir string `json:"state_dir"`
	Socket   string `json:"socket"`
	Agents   int    `json:"agents"`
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

func environment(c config) ([]string, error) {
	u, err := url.Parse(c.ModelURL)
	if err != nil {
		return nil, err
	}
	noProxy := "localhost,127.0.0.1"
	if host, _, err := net.SplitHostPort(u.Host); err == nil && host != "localhost" && host != "127.0.0.1" {
		noProxy += "," + host
	}
	env := []string{"HOME=" + filepath.Join(c.StateDir, "home"), "TMPDIR=" + filepath.Join(c.StateDir, "tmp"),
		"PATH=/usr/bin:/bin", "SHELL=/bin/bash", "FX_AUTO_UPGRADE=0", "NO_PROXY=" + noProxy,
		"HTTPS_PROXY=http://127.0.0.1:1", "HTTP_PROXY=http://127.0.0.1:1"}
	if c.CAFile != "" {
		env = append(env, "SSL_CERT_FILE="+c.CAFile)
	}
	return env, nil
}

func writeHome(c config) ([]string, error) {
	profile := filepath.Join(c.StateDir, "home", ".fx")
	for _, dir := range []string{profile, filepath.Join(c.StateDir, "tmp")} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, err
		}
	}
	settings, err := json.Marshal(map[string]any{
		"provider": provider,
		"providers": map[string]any{provider: map[string]any{
			"protocol": "openai-responses",
			"base_url": strings.TrimSuffix(c.ModelURL, "/responses"),
			"auth":     map[string]string{"type": "none"},
		}},
		"models":          map[string]string{provider: c.Model},
		"permission_mode": "full-access",
		"auto_upgrade":    false,
		"session_titles":  false,
	})
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(filepath.Join(profile, "settings.json"), settings, 0o600); err != nil {
		return nil, err
	}
	return environment(c)
}

type process struct {
	cmd   *exec.Cmd
	stdin io.WriteCloser
	out   io.Reader
	log   string
}

type spawn func(agent int, cwd string) (*process, error)

func processes(c config, fx string, env []string, start func(func() error) error) spawn {
	return func(agent int, cwd string) (*process, error) {
		p := &process{log: filepath.Join(c.StateDir, fmt.Sprintf("fx-%d.stderr", agent))}
		stderr, err := os.Create(p.log)
		if err != nil {
			return nil, err
		}
		defer stderr.Close()
		p.cmd = exec.Command(fx, "acp")
		p.cmd.Env, p.cmd.Dir, p.cmd.Stderr = env, cwd, stderr
		p.cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
		if p.stdin, err = p.cmd.StdinPipe(); err != nil {
			return nil, err
		}
		if p.out, err = p.cmd.StdoutPipe(); err != nil {
			return nil, err
		}
		return p, start(p.cmd.Start)
	}
}

func (p *process) lastWords() string {
	data, err := os.ReadFile(p.log)
	if err != nil {
		return err.Error()
	}
	return strings.TrimSpace(string(data[max(0, len(data)-stderrTail):]))
}
