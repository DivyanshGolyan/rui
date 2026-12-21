package main

import (
	"bytes"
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

const catalogModel = "gpt-5.5"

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

type server struct {
	cmd    *exec.Cmd
	stdin  io.WriteCloser
	stdout io.Reader
	log    string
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
	home := filepath.Join(c.StateDir, "home")
	env := []string{"HOME=" + home, "CODEX_HOME=" + home, "TMPDIR=" + filepath.Join(c.StateDir, "tmp"),
		"PATH=/usr/bin:/bin", "SHELL=/bin/bash", "NO_PROXY=" + noProxy,
		"HTTPS_PROXY=http://127.0.0.1:1", "HTTP_PROXY=http://127.0.0.1:1", "RUST_LOG=warn"}
	if c.CAFile != "" {
		env = append(env, "CODEX_CA_CERTIFICATE="+c.CAFile)
	}
	return env, nil
}

func catalog(c config, codex, path string, env []string) ([]byte, error) {
	var data []byte
	var err error
	if path != "" {
		data, err = os.ReadFile(path)
	} else {
		cmd := exec.Command(codex, "debug", "models", "--bundled")
		cmd.Env = env
		data, err = cmd.Output()
	}
	if err != nil {
		return nil, fmt.Errorf("model catalog: %w", err)
	}
	var all struct {
		Models []map[string]json.RawMessage `json:"models"`
	}
	if err := json.Unmarshal(data, &all); err != nil {
		return nil, fmt.Errorf("model catalog: %w", err)
	}
	for _, m := range all.Models {
		if string(m["slug"]) != quote(catalogModel) {
			continue
		}
		m["slug"] = json.RawMessage(quote(c.Model))
		return json.Marshal(map[string]any{"models": []any{m}})
	}
	return nil, fmt.Errorf("model catalog has no %s entry", catalogModel)
}

func quote(s string) string {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(s); err != nil {
		panic(err)
	}
	return strings.TrimSuffix(b.String(), "\n")
}

func writeHome(c config, codex, catalogPath string, env []string) error {
	home := filepath.Join(c.StateDir, "home")
	for _, dir := range []string{home, filepath.Join(c.StateDir, "tmp")} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return err
		}
	}
	models, err := catalog(c, codex, catalogPath, env)
	if err != nil {
		return err
	}
	modelsFile := filepath.Join(c.StateDir, "models.json")
	if err := os.WriteFile(modelsFile, models, 0o600); err != nil {
		return err
	}
	toml := fmt.Sprintf(`model = %s
model_catalog_json = %s
model_provider = "localbench"
check_for_update_on_startup = false
[features]
plugins = false
recommended_plugins = false
[analytics]
enabled = false
[feedback]
enabled = false
[model_providers.localbench]
name = "localbench"
base_url = %s
wire_api = "responses"
requires_openai_auth = false
supports_websockets = false
request_max_retries = 0
stream_max_retries = 0
`, quote(c.Model), quote(modelsFile), quote(strings.TrimSuffix(c.ModelURL, "/responses")))
	return os.WriteFile(filepath.Join(home, "config.toml"), []byte(toml), 0o600)
}

func startServer(c config, codex, catalogPath string) (*server, error) {
	env, err := environment(c)
	if err != nil {
		return nil, err
	}
	if err := writeHome(c, codex, catalogPath, env); err != nil {
		return nil, err
	}
	s := &server{log: filepath.Join(c.StateDir, "codex.stderr")}
	errors, err := os.Create(s.log)
	if err != nil {
		return nil, err
	}
	defer errors.Close()
	s.cmd = exec.Command(codex, "app-server", "--listen", "stdio://")
	s.cmd.Env, s.cmd.Dir, s.cmd.Stderr = env, c.StateDir, errors
	s.cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
	if s.stdin, err = s.cmd.StdinPipe(); err != nil {
		return nil, err
	}
	if s.stdout, err = s.cmd.StdoutPipe(); err != nil {
		return nil, err
	}
	return s, s.cmd.Start()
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
