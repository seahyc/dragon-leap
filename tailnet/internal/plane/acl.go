package plane

import (
	"encoding/json"
	"fmt"
	"net"
	"regexp"
	"strconv"
	"strings"
)

// Policy is the product's typed ACL. It is validated here (accounts must exist, tags must
// have owners, ports must parse) and then rendered to Headscale's policy format. Default
// deny: only rules listed here, plus the same-account baseline, allow traffic.
type Policy struct {
	Groups    map[string][]string `json:"groups,omitempty"`
	TagOwners map[string][]string `json:"tag_owners,omitempty"`
	Rules     []Rule              `json:"rules"`
}

type Rule struct {
	Action string   `json:"action"`
	Src    []string `json:"src"`
	Dst    []Dest   `json:"dst"`
	Proto  string   `json:"proto,omitempty"`
}

type Dest struct {
	To    string `json:"to"`
	Ports string `json:"ports"`
}

var (
	nameRe  = regexp.MustCompile(`^[a-z][a-z0-9-]{1,31}$`)
	portsRe = regexp.MustCompile(`^(\*|\d{1,5}(-\d{1,5})?(,\d{1,5}(-\d{1,5})?)*)$`)
)

func validPorts(s string) bool {
	if !portsRe.MatchString(s) {
		return false
	}
	if s == "*" {
		return true
	}
	for _, part := range strings.Split(s, ",") {
		lo, hi := part, part
		if i := strings.Index(part, "-"); i >= 0 {
			lo, hi = part[:i], part[i+1:]
		}
		a, _ := strconv.Atoi(lo)
		b, _ := strconv.Atoi(hi)
		if a < 1 || b > 65535 || a > b {
			return false
		}
	}
	return true
}

// selector checks one src/dst selector and returns its Headscale form.
func (p *Policy) selector(sel string, accounts map[string]bool, owned bool) (string, error) {
	switch {
	case sel == "*":
		return "*", nil
	case strings.HasPrefix(sel, "account:"):
		n := strings.TrimPrefix(sel, "account:")
		if !accounts[n] {
			return "", fmt.Errorf("selector %q: no such account", sel)
		}
		return n + "@", nil
	case strings.HasPrefix(sel, "group:"):
		if _, ok := p.Groups[sel]; !ok {
			return "", fmt.Errorf("selector %q: group is not defined", sel)
		}
		return sel, nil
	case strings.HasPrefix(sel, "tag:"):
		if _, ok := p.TagOwners[sel]; !ok {
			return "", fmt.Errorf("selector %q: tag has no entry in tag_owners", sel)
		}
		return sel, nil
	}
	if ip := net.ParseIP(sel); ip != nil && ip.To4() != nil && !strings.Contains(sel, ":") {
		return sel, nil
	}
	if ip, _, err := net.ParseCIDR(sel); err == nil && ip.To4() != nil && !strings.Contains(sel, ":") {
		return sel, nil
	}
	return "", fmt.Errorf("selector %q: use account:NAME, group:NAME, tag:NAME, *, or an IPv4 address or CIDR", sel)
}

// Render validates p against the known accounts and returns the Headscale policy document.
func (p *Policy) Render(accounts map[string]bool, sameAccount bool) (map[string]any, []string) {
	var errs []string
	add := func(f string, a ...any) { errs = append(errs, fmt.Sprintf(f, a...)) }
	groups := map[string][]string{}
	for g, members := range p.Groups {
		if !strings.HasPrefix(g, "group:") || !nameRe.MatchString(strings.TrimPrefix(g, "group:")) {
			add("group %q: name must be group:<lowercase-name>", g)
			continue
		}
		for _, m := range members {
			if !accounts[m] {
				add("group %s: no such account %q", g, m)
				continue
			}
			groups[g] = append(groups[g], m+"@")
		}
		if groups[g] == nil {
			groups[g] = []string{}
		}
	}
	tagOwners := map[string][]string{}
	for t, owners := range p.TagOwners {
		if !strings.HasPrefix(t, "tag:") || !nameRe.MatchString(strings.TrimPrefix(t, "tag:")) {
			add("tag %q: name must be tag:<lowercase-name>", t)
			continue
		}
		tagOwners[t] = []string{}
		for _, o := range owners {
			switch {
			case strings.HasPrefix(o, "group:"):
				if _, ok := p.Groups[o]; !ok {
					add("tag %s: owner group %q is not defined", t, o)
				} else {
					tagOwners[t] = append(tagOwners[t], o)
				}
			case accounts[o]:
				tagOwners[t] = append(tagOwners[t], o+"@")
			default:
				add("tag %s: owner %q is not an account or group", t, o)
			}
		}
		if len(owners) == 0 {
			add("tag %s: needs at least one owner", t)
		}
	}
	acls := []map[string]any{}
	if sameAccount {
		for _, a := range sortedKeys(accounts) {
			acls = append(acls, map[string]any{"action": "accept", "src": []string{a + "@"}, "dst": []string{a + "@:*"}})
		}
	}
	for i, r := range p.Rules {
		if r.Action != "accept" {
			add("rule %d: action must be \"accept\"", i+1)
		}
		switch r.Proto {
		case "", "tcp", "udp", "icmp":
		default:
			add("rule %d: proto must be empty, tcp, udp or icmp", i+1)
		}
		if len(r.Src) == 0 || len(r.Dst) == 0 {
			add("rule %d: needs src and dst", i+1)
		}
		var src, dst []string
		for _, s := range r.Src {
			h, err := p.selector(s, accounts, false)
			if err != nil {
				add("rule %d: %v", i+1, err)
			}
			src = append(src, h)
		}
		for _, d := range r.Dst {
			h, err := p.selector(d.To, accounts, false)
			if err != nil {
				add("rule %d: %v", i+1, err)
			}
			if !validPorts(d.Ports) {
				add("rule %d: ports %q: use * or ports and ranges like 22,80-90", i+1, d.Ports)
			}
			dst = append(dst, h+":"+d.Ports)
		}
		a := map[string]any{"action": "accept", "src": src, "dst": dst}
		if r.Proto != "" {
			a["proto"] = r.Proto
		}
		acls = append(acls, a)
	}
	out := map[string]any{"acls": acls}
	if len(groups) > 0 {
		out["groups"] = groups
	}
	if len(tagOwners) > 0 {
		out["tagOwners"] = tagOwners
	}
	return out, errs
}

// Summary describes the change from old to p for a proposal card.
func Summary(old, p *Policy) string {
	o := &Policy{}
	if old != nil {
		o = old
	}
	return fmt.Sprintf("rules %d -> %d, groups %d -> %d, tags %d -> %d",
		len(o.Rules), len(p.Rules), len(o.Groups), len(p.Groups), len(o.TagOwners), len(p.TagOwners))
}

func DecodePolicy(raw json.RawMessage) (*Policy, error) {
	var p Policy
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&p); err != nil {
		return nil, fmt.Errorf("policy: %w", err)
	}
	if p.Rules == nil {
		p.Rules = []Rule{}
	}
	return &p, nil
}
