package dragond

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/seahyc/dragon-leap/tailnet/internal/fsutil"
)

// Engine supervises the pinned tailscaled. State and socket live in dragond's private
// directory, so a Tailscale install elsewhere on the host is never touched.
type Engine struct {
	cfg  *Config
	mode string
	mu   sync.Mutex
	cmd  *exec.Cmd
	up   bool
	err  string
}

func NewEngine(c *Config, mode string) *Engine { return &Engine{cfg: c, mode: mode} }

func (e *Engine) Running() (bool, string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.up, e.err
}

func (e *Engine) args() []string {
	c := &e.cfg.Engine
	a := []string{
		"--state=" + e.cfg.engineDir() + "/tailscaled.state",
		"--statedir=" + e.cfg.engineDir(),
		"--socket=" + e.cfg.engineSocket(),
		fmt.Sprintf("--port=%d", c.UDPPort),
		"--no-logs-no-support", // no log upload to Tailscale's servers
	}
	if e.mode == "userspace" {
		a = append(a, "--tun=userspace-networking")
		if c.Socks5 != "" {
			a = append(a, "--socks5-server="+c.Socks5)
		}
	} else {
		a = append(a, "--tun="+c.TunName)
	}
	return a
}

func (e *Engine) Run(ctx context.Context) {
	backoff := time.Second
	for ctx.Err() == nil {
		err := e.once(ctx)
		e.mu.Lock()
		e.up = false
		if err != nil {
			e.err = err.Error()
		}
		e.mu.Unlock()
		if ctx.Err() != nil {
			return
		}
		log.Printf("engine: exited: %v; restarting in %s", err, backoff)
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		if backoff < 30*time.Second {
			backoff *= 2
		}
	}
}

func (e *Engine) once(ctx context.Context) error {
	if err := fsutil.EnsureDir(e.cfg.engineDir(), 0o700); err != nil {
		return err
	}
	if want := e.cfg.Engine.SHA256; want != "" {
		b, err := os.ReadFile(e.cfg.Engine.Binary)
		if err != nil {
			return err
		}
		h := sha256.Sum256(b)
		if hex.EncodeToString(h[:]) != want {
			return fmt.Errorf("engine binary does not match the pinned sha256")
		}
	}
	os.Remove(e.cfg.engineSocket())
	cmd := exec.CommandContext(ctx, e.cfg.Engine.Binary, e.args()...)
	cmd.Env = append(os.Environ(), "TS_NO_LOGS_NO_SUPPORT=true")
	cmd.Stdout, cmd.Stderr = lw("engine: "), lw("engine: ")
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = 10 * time.Second
	if err := cmd.Start(); err != nil {
		return err
	}
	e.mu.Lock()
	e.cmd, e.up, e.err = cmd, true, ""
	e.mu.Unlock()
	return cmd.Wait()
}

// CLI runs the pinned tailscale CLI against our private socket.
func (e *Engine) CLI(ctx context.Context, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, e.cfg.Engine.CLI, append([]string{"--socket=" + e.cfg.engineSocket()}, args...)...)
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	err := cmd.Run()
	s := strings.TrimSpace(out.String())
	if len(s) > 2000 {
		s = s[:2000]
	}
	if err != nil {
		return s, fmt.Errorf("%s", firstNonEmpty(s, err.Error()))
	}
	return s, nil
}

func firstNonEmpty(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

type logW struct{ p string }

func lw(p string) io.Writer { return &logW{p} }
func (w *logW) Write(b []byte) (int, error) {
	for _, l := range strings.Split(strings.TrimRight(string(b), "\n"), "\n") {
		log.Printf("%s%s", w.p, l)
	}
	return len(b), nil
}
