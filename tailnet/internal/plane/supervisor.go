package plane

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/seahyc/dragon-leap/tailnet/internal/fsutil"
)

// Supervisor runs the pinned Headscale as a child process. The binary's sha256 is verified
// before every start, and the child is restarted with backoff if it dies.
type Supervisor struct {
	cfg   *Config
	up    atomic.Bool
	mu    sync.Mutex
	apiK  string
	child *exec.Cmd
}

func NewSupervisor(c *Config) *Supervisor { return &Supervisor{cfg: c} }

func (s *Supervisor) Up() bool { return s.up.Load() }

func (s *Supervisor) APIKey() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.apiK
}

func (s *Supervisor) keyPath() string { return s.cfg.StateDir + "/headscale-api.key" }

// VerifyBinary checks the headscale binary against the pinned checksum (when configured).
func VerifyBinary(path, want string) error {
	f, err := os.Open(path)
	if err != nil {
		return fmt.Errorf("headscale binary: %w", err)
	}
	defer f.Close()
	if want == "" {
		return nil
	}
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return err
	}
	if got := hex.EncodeToString(h.Sum(nil)); got != want {
		return fmt.Errorf("headscale binary %s has sha256 %s, config pins %s: refusing to run it", path, got, want)
	}
	return nil
}

// WriteConfigs renders the Headscale config files.
func (s *Supervisor) WriteConfigs() error {
	c := s.cfg
	if err := fsutil.EnsureDir(c.hsDir(), 0o700); err != nil {
		return err
	}
	if err := fsutil.WriteAtomic(c.hsConfPath(), []byte(RenderHeadscaleConfig(c)), 0o600); err != nil {
		return err
	}
	if len(c.DERP.ExtraRegion) > 0 {
		return fsutil.WriteAtomic(c.hsDERPPath(), []byte(RenderExtraDERP(c)), 0o600)
	}
	return nil
}

func (s *Supervisor) hsCmd(ctx context.Context, args ...string) *exec.Cmd {
	return exec.CommandContext(ctx, s.cfg.Headscale.Binary, append([]string{"-c", s.cfg.hsConfPath()}, args...)...)
}

// Run starts Headscale and keeps it running until ctx ends.
func (s *Supervisor) Run(ctx context.Context) {
	backoff := time.Second
	for ctx.Err() == nil {
		if err := VerifyBinary(s.cfg.Headscale.Binary, s.cfg.Headscale.SHA256); err != nil {
			log.Printf("supervisor: %v", err)
			sleep(ctx, 30*time.Second)
			continue
		}
		cmd := s.hsCmd(ctx, "serve")
		cmd.Stdout, cmd.Stderr = prefixWriter("headscale: "), prefixWriter("headscale: ")
		cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
		cmd.WaitDelay = 10 * time.Second
		started := time.Now()
		if err := cmd.Start(); err != nil {
			log.Printf("supervisor: start: %v", err)
		} else {
			s.mu.Lock()
			s.child = cmd
			s.mu.Unlock()
			go s.watchReady(ctx, cmd)
			err := cmd.Wait()
			s.up.Store(false)
			if ctx.Err() == nil {
				log.Printf("supervisor: headscale exited: %v", err)
			}
		}
		if time.Since(started) > time.Minute {
			backoff = time.Second
		}
		sleep(ctx, backoff)
		if backoff < 30*time.Second {
			backoff *= 2
		}
	}
}

func sleep(ctx context.Context, d time.Duration) {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
	case <-t.C:
	}
}

func (s *Supervisor) watchReady(ctx context.Context, cmd *exec.Cmd) {
	for i := 0; i < 120 && ctx.Err() == nil; i++ {
		if cmd.ProcessState != nil {
			return
		}
		resp, err := http.Get("http://" + s.cfg.Headscale.Listen + "/health")
		if err == nil {
			resp.Body.Close()
			if resp.StatusCode == 200 {
				if err := s.ensureAPIKey(ctx); err != nil {
					log.Printf("supervisor: api key: %v", err)
					return
				}
				s.up.Store(true)
				log.Printf("supervisor: headscale is up")
				return
			}
		}
		time.Sleep(500 * time.Millisecond)
	}
}

// ensureAPIKey makes sure we hold a Headscale API key that works and has more than 30 days
// left; otherwise it creates one (90 days) and expires the old.
func (s *Supervisor) ensureAPIKey(ctx context.Context) error {
	path := s.keyPath()
	if k, err := fsutil.ReadSecret(path); err == nil && k != "" {
		fi, _ := os.Stat(path)
		hs := NewHS(s.cfg.Headscale.Listen, func() string { return k })
		cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
		if _, err := hs.Users(cctx); err == nil && time.Since(fi.ModTime()) < 60*24*time.Hour {
			s.mu.Lock()
			s.apiK = k
			s.mu.Unlock()
			return nil
		}
	}
	old, _ := fsutil.ReadSecret(path)
	out, err := s.hsCmd(ctx, "apikeys", "create", "--expiration", "90d", "-o", "json").Output()
	if err != nil {
		return fmt.Errorf("creating api key: %w", err)
	}
	var k string
	if err := json.Unmarshal(bytes.TrimSpace(out), &k); err != nil || k == "" {
		return fmt.Errorf("unexpected apikeys output")
	}
	if err := fsutil.WriteAtomic(path, []byte(k+"\n"), 0o600); err != nil {
		return err
	}
	if parts := strings.Split(old, "-"); len(parts) >= 3 && parts[1] == "api" {
		_ = s.hsCmd(ctx, "apikeys", "expire", "--prefix", parts[2]).Run() // retire the key we replaced
	}
	s.mu.Lock()
	s.apiK = k
	s.mu.Unlock()
	return nil
}

type prefixW struct{ p string }

func prefixWriter(p string) io.Writer { return &prefixW{p} }
func (w *prefixW) Write(b []byte) (int, error) {
	for _, l := range strings.Split(strings.TrimRight(string(b), "\n"), "\n") {
		log.Printf("%s%s", w.p, l)
	}
	return len(b), nil
}
