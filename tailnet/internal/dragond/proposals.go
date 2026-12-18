package dragond

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/seahyc/dragon-leap/tailnet/internal/fsutil"
)

// Proposals keep the propose-before-change contract: an agent may propose an exit node or a
// subnet route with evidence, but only the user's answer applies it.
type Proposal struct {
	ID        string     `json:"id"`
	Kind      string     `json:"kind"` // exit | routes
	Value     string     `json:"value"`
	Why       string     `json:"why"`
	By        string     `json:"by"`
	Status    string     `json:"status"` // open | applied | declined | failed
	Error     string     `json:"error,omitempty"`
	CreatedAt time.Time  `json:"created_at"`
	DecidedAt *time.Time `json:"decided_at,omitempty"`
}

type ProposalStore struct {
	path string
	mu   sync.Mutex
}

func NewProposalStore(dir string) *ProposalStore {
	return &ProposalStore{path: filepath.Join(dir, "proposals.json")}
}

func (s *ProposalStore) load() (items []Proposal, next int) {
	b, err := os.ReadFile(s.path)
	if err != nil {
		return nil, 0
	}
	var f struct {
		Items []Proposal `json:"items"`
		Next  int        `json:"next"`
	}
	json.Unmarshal(b, &f)
	return f.Items, f.Next
}

func (s *ProposalStore) save(items []Proposal, next int) error {
	b, _ := json.MarshalIndent(map[string]any{"items": items, "next": next}, "", "  ")
	return fsutil.WriteAtomic(s.path, b, 0o600)
}

func (s *ProposalStore) List() []Proposal {
	s.mu.Lock()
	defer s.mu.Unlock()
	items, _ := s.load()
	if items == nil {
		items = []Proposal{}
	}
	return items
}

func validateProposal(kind, value string) error {
	switch kind {
	case "exit":
		if value == "" {
			return errors.New("value must name the peer to use as the exit node")
		}
	case "routes":
		if _, _, err := net.ParseCIDR(value); err != nil {
			return fmt.Errorf("value must be a CIDR such as 192.168.1.0/24")
		}
	default:
		return errors.New("kind must be exit or routes")
	}
	return nil
}

func (s *ProposalStore) Add(p Proposal) (Proposal, error) {
	if err := validateProposal(p.Kind, p.Value); err != nil {
		return p, &ActionError{400, err.Error()}
	}
	if len(p.Why) < 3 {
		return p, &ActionError{400, "a proposal needs a why: the evidence for the change"}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	items, next := s.load()
	next++
	p.ID, p.Status, p.CreatedAt = fmt.Sprintf("p%d", next), "open", time.Now().UTC()
	return p, s.save(append(items, p), next)
}

// Answer records the user's decision and, for yes, applies it through apply.
func (s *ProposalStore) Answer(ctx context.Context, id, answer string, apply func(Proposal) error) (Proposal, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	items, next := s.load()
	for i := range items {
		if items[i].ID != id {
			continue
		}
		if items[i].Status != "open" {
			return items[i], &ActionError{409, "proposal " + id + " is already " + items[i].Status}
		}
		now := time.Now().UTC()
		items[i].DecidedAt = &now
		switch answer {
		case "no":
			items[i].Status = "declined"
		case "yes":
			if err := apply(items[i]); err != nil {
				items[i].Status, items[i].Error = "failed", err.Error()
			} else {
				items[i].Status = "applied"
			}
		default:
			return items[i], &ActionError{400, "answer must be yes or no"}
		}
		return items[i], s.save(items, next)
	}
	return Proposal{}, &ActionError{404, "no such proposal"}
}
