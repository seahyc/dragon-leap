package plane

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/seahyc/dragon-leap/tailnet/internal/fsutil"
)

// Scopes a token can hold. "admin" expands to all of them.
var AllScopes = []string{
	"accounts:read", "accounts:write", "devices:read", "devices:write", "pairing:write",
	"netmap:read", "acl:read", "acl:propose", "acl:write", "derp:read", "audit:read", "tokens:admin",
}

// Presets for `token create --preset`.
var Presets = map[string][]string{
	"admin":         AllScopes,
	"agent-read":    {"accounts:read", "devices:read", "netmap:read", "acl:read", "derp:read", "audit:read"},
	"agent-propose": {"accounts:read", "devices:read", "netmap:read", "acl:read", "acl:propose", "derp:read", "audit:read"},
}

type Token struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	Hash      string    `json:"hash"` // sha256 of the secret; the secret itself is shown once
	Scopes    []string  `json:"scopes"`
	Account   string    `json:"account,omitempty"` // restrict to one account
	CreatedAt time.Time `json:"created_at"`
}

func (t *Token) Has(scope string) bool {
	for _, s := range t.Scopes {
		if s == scope || s == "admin" {
			return true
		}
	}
	return false
}

type Proposal struct {
	ID        string          `json:"id"`
	By        string          `json:"by"`
	Why       string          `json:"why"`
	Policy    json.RawMessage `json:"policy"`
	Status    string          `json:"status"` // open, approved, rejected
	CreatedAt time.Time       `json:"created_at"`
	DecidedAt *time.Time      `json:"decided_at,omitempty"`
	DecidedBy string          `json:"decided_by,omitempty"`
	Summary   string          `json:"diff_summary"`
	Base      string          `json:"base,omitempty"` // the applied policy this was proposed against
}

type ACLState struct {
	Policy    json.RawMessage `json:"policy"`
	UpdatedAt time.Time       `json:"updated_at"`
	UpdatedBy string          `json:"updated_by"`
}

type stateFile struct {
	Tokens    []Token    `json:"tokens"`
	Proposals []Proposal `json:"proposals"`
	ACL       *ACLState  `json:"acl,omitempty"`
	NextID    int        `json:"next_id"`
}

// Store keeps plane-owned state: API tokens (hashes only), ACL proposals, the typed policy and
// the audit log. Plain files, atomic writes, 0600. Headscale holds devices and keys.
type Store struct {
	dir string
	mu  sync.Mutex
	// cache of state.json, valid while its mtime and size are unchanged (writes rename a
	// fresh file in), so a flood of bad tokens never re-parses the file.
	cache    stateFile
	cacheKey string
	cached   bool
}

func OpenStore(dir string) (*Store, error) {
	if err := fsutil.EnsureDir(dir, 0o700); err != nil {
		return nil, err
	}
	return &Store{dir: dir}, nil
}

func (s *Store) path() string { return filepath.Join(s.dir, "state.json") }

func (s *Store) load() (stateFile, error) {
	var st stateFile
	b, err := os.ReadFile(s.path())
	if errors.Is(err, os.ErrNotExist) {
		return st, nil
	}
	if err != nil {
		return st, err
	}
	return st, json.Unmarshal(b, &st)
}

func (s *Store) save(st stateFile) error {
	b, _ := json.MarshalIndent(st, "", "  ")
	return fsutil.WriteAtomic(s.path(), b, 0o600)
}

func (s *Store) update(f func(*stateFile) error) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	st, err := s.load()
	if err != nil {
		return err
	}
	if err := f(&st); err != nil {
		return err
	}
	return s.save(st)
}

func (s *Store) read() (stateFile, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	fi, err := os.Stat(s.path())
	if err != nil {
		return s.load()
	}
	key := fmt.Sprintf("%d-%d", fi.ModTime().UnixNano(), fi.Size())
	if s.cached && s.cacheKey == key {
		return s.cache, nil
	}
	st, err := s.load()
	if err == nil {
		s.cache, s.cacheKey, s.cached = st, key, true
	}
	return st, err
}

func hashSecret(secret string) string {
	h := sha256.Sum256([]byte(secret))
	return hex.EncodeToString(h[:])
}

// CreateToken makes a token and returns its secret, which is never stored.
func (s *Store) CreateToken(name string, scopes []string, account string) (Token, string, error) {
	for _, sc := range scopes {
		if sc != "admin" && !contains(AllScopes, sc) {
			return Token{}, "", fmt.Errorf("unknown scope %q", sc)
		}
	}
	if name == "" {
		return Token{}, "", errors.New("token name is required")
	}
	var tok Token
	var secret string
	err := s.update(func(st *stateFile) error {
		for _, t := range st.Tokens {
			if t.Name == name {
				return fmt.Errorf("a token named %q already exists", name)
			}
		}
		st.NextID++
		id := fmt.Sprintf("t%d", st.NextID)
		raw := make([]byte, 32)
		if _, err := rand.Read(raw); err != nil {
			return err
		}
		secret = "dpl_" + id + "_" + base64.RawURLEncoding.EncodeToString(raw)
		tok = Token{ID: id, Name: name, Hash: hashSecret(secret), Scopes: scopes, Account: account, CreatedAt: time.Now().UTC()}
		st.Tokens = append(st.Tokens, tok)
		return nil
	})
	return tok, secret, err
}

// Authenticate resolves a bearer secret. Format dpl_<id>_<random>.
func (s *Store) Authenticate(secret string) (*Token, bool) {
	parts := strings.SplitN(secret, "_", 3)
	if len(parts) != 3 || parts[0] != "dpl" || len(parts[2]) != 43 || !tokenIDRe.MatchString(parts[1]) {
		return nil, false
	}
	st, err := s.read()
	if err != nil {
		return nil, false
	}
	want := hashSecret(secret)
	for i := range st.Tokens {
		t := st.Tokens[i]
		if t.ID == parts[1] && subtle.ConstantTimeCompare([]byte(t.Hash), []byte(want)) == 1 {
			return &t, true
		}
	}
	return nil, false
}

func (s *Store) Tokens() ([]Token, error) {
	st, err := s.read()
	return st.Tokens, err
}

func (s *Store) DeleteToken(id string) error {
	return s.update(func(st *stateFile) error {
		for i, t := range st.Tokens {
			if t.ID == id {
				st.Tokens = append(st.Tokens[:i], st.Tokens[i+1:]...)
				return nil
			}
		}
		return errNotFound
	})
}

var tokenIDRe = regexp.MustCompile(`^t[0-9]{1,9}$`)

var errNotFound = errors.New("not found")

func (s *Store) ACL() (*ACLState, error) {
	st, err := s.read()
	return st.ACL, err
}

func (s *Store) SetACL(policy json.RawMessage, by string) error {
	return s.update(func(st *stateFile) error {
		st.ACL = &ACLState{Policy: policy, UpdatedAt: time.Now().UTC(), UpdatedBy: by}
		return nil
	})
}

func (s *Store) AddProposal(p Proposal) (Proposal, error) {
	err := s.update(func(st *stateFile) error {
		open := 0
		for _, x := range st.Proposals {
			if x.Status == "open" {
				open++
			}
		}
		if open >= 50 {
			return errors.New("too many open proposals: decide some before proposing more")
		}
		st.NextID++
		p.ID = fmt.Sprintf("p%d", st.NextID)
		p.Status, p.CreatedAt = "open", time.Now().UTC()
		st.Proposals = append(st.Proposals, p)
		return nil
	})
	return p, err
}

func (s *Store) Proposals() ([]Proposal, error) {
	st, err := s.read()
	return st.Proposals, err
}

func (s *Store) Decide(id, status, by string) (Proposal, error) {
	var out Proposal
	err := s.update(func(st *stateFile) error {
		for i := range st.Proposals {
			if st.Proposals[i].ID == id {
				if st.Proposals[i].Status != "open" {
					return fmt.Errorf("proposal %s is already %s", id, st.Proposals[i].Status)
				}
				now := time.Now().UTC()
				st.Proposals[i].Status, st.Proposals[i].DecidedAt, st.Proposals[i].DecidedBy = status, &now, by
				out = st.Proposals[i]
				return nil
			}
		}
		return errNotFound
	})
	return out, err
}

// Audit event: every mutation, with actor and reason.
type AuditEvent struct {
	TS     time.Time `json:"ts"`
	Actor  string    `json:"actor"`
	Action string    `json:"action"`
	Target string    `json:"target,omitempty"`
	Reason string    `json:"reason,omitempty"`
	OK     bool      `json:"ok"`
	Detail string    `json:"detail,omitempty"`
}

func (s *Store) Audit(e AuditEvent) {
	s.mu.Lock()
	defer s.mu.Unlock()
	e.TS = time.Now().UTC()
	b, _ := json.Marshal(e)
	f, err := os.OpenFile(filepath.Join(s.dir, "audit.jsonl"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	f.Write(append(b, '\n'))
	f.Sync()
}

// AuditTail returns the newest n events, newest first.
func (s *Store) AuditTail(n int) ([]AuditEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	b, err := os.ReadFile(filepath.Join(s.dir, "audit.jsonl"))
	if errors.Is(err, os.ErrNotExist) {
		return []AuditEvent{}, nil
	}
	if err != nil {
		return nil, err
	}
	lines := strings.Split(strings.TrimSpace(string(b)), "\n")
	out := []AuditEvent{}
	for i := len(lines) - 1; i >= 0 && len(out) < n; i-- {
		var e AuditEvent
		if json.Unmarshal([]byte(lines[i]), &e) == nil {
			out = append(out, e)
		}
	}
	return out, nil
}

func contains(l []string, s string) bool {
	for _, x := range l {
		if x == s {
			return true
		}
	}
	return false
}

func sortedKeys[V any](m map[string]V) []string {
	k := make([]string, 0, len(m))
	for x := range m {
		k = append(k, x)
	}
	sort.Strings(k)
	return k
}
