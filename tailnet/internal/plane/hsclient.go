package plane

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// HS is the REST client for the supervised Headscale. Only this package talks to it.
type HS struct {
	base string
	key  func() string
	hc   *http.Client
}

func NewHS(listen string, key func() string) *HS {
	return &HS{base: "http://" + listen + "/api/v1", key: key, hc: &http.Client{Timeout: 15 * time.Second}}
}

type HSError struct {
	Status int
	Msg    string
}

func (e *HSError) Error() string { return fmt.Sprintf("headscale %d: %s", e.Status, e.Msg) }

func (h *HS) do(ctx context.Context, method, path string, in, out any) error {
	var body io.Reader
	if in != nil {
		b, _ := json.Marshal(in)
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, h.base+path, body)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+h.key())
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := h.hc.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if resp.StatusCode/100 != 2 {
		var e struct {
			Message string `json:"message"`
		}
		_ = json.Unmarshal(b, &e)
		if e.Message == "" {
			e.Message = string(bytes.TrimSpace(b))
		}
		return &HSError{resp.StatusCode, e.Message}
	}
	if out != nil && len(b) > 0 {
		return json.Unmarshal(b, out)
	}
	return nil
}

type HSUser struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	CreatedAt string `json:"createdAt"`
}

type HSPreAuthKey struct {
	User       HSUser   `json:"user"`
	ID         string   `json:"id"`
	Key        string   `json:"key"`
	Reusable   bool     `json:"reusable"`
	Ephemeral  bool     `json:"ephemeral"`
	Used       bool     `json:"used"`
	Expiration string   `json:"expiration"`
	CreatedAt  string   `json:"createdAt"`
	ACLTags    []string `json:"aclTags"`
}

type HSNode struct {
	ID              string   `json:"id"`
	Name            string   `json:"name"`
	GivenName       string   `json:"givenName"`
	User            HSUser   `json:"user"`
	IPAddresses     []string `json:"ipAddresses"`
	Online          bool     `json:"online"`
	LastSeen        string   `json:"lastSeen"`
	Expiry          string   `json:"expiry"`
	CreatedAt       string   `json:"createdAt"`
	Tags            []string `json:"tags"`
	ApprovedRoutes  []string `json:"approvedRoutes"`
	AvailableRoutes []string `json:"availableRoutes"`
}

func (h *HS) Health(ctx context.Context) error {
	return h.do(ctx, "GET", "/health", nil, nil)
}

func (h *HS) Users(ctx context.Context) ([]HSUser, error) {
	var r struct {
		Users []HSUser `json:"users"`
	}
	err := h.do(ctx, "GET", "/user", nil, &r)
	return r.Users, err
}

func (h *HS) CreateUser(ctx context.Context, name string) (HSUser, error) {
	var r struct {
		User HSUser `json:"user"`
	}
	err := h.do(ctx, "POST", "/user", map[string]string{"name": name}, &r)
	return r.User, err
}

func (h *HS) Nodes(ctx context.Context) ([]HSNode, error) {
	var r struct {
		Nodes []HSNode `json:"nodes"`
	}
	err := h.do(ctx, "GET", "/node", nil, &r)
	return r.Nodes, err
}

func (h *HS) Node(ctx context.Context, id string) (HSNode, error) {
	var r struct {
		Node HSNode `json:"node"`
	}
	err := h.do(ctx, "GET", "/node/"+url.PathEscape(id), nil, &r)
	return r.Node, err
}

func (h *HS) DeleteNode(ctx context.Context, id string) error {
	return h.do(ctx, "DELETE", "/node/"+url.PathEscape(id), nil, nil)
}

func (h *HS) CreatePreAuthKey(ctx context.Context, userID string, expires time.Time, tags []string) (HSPreAuthKey, error) {
	var r struct {
		Key HSPreAuthKey `json:"preAuthKey"`
	}
	if tags == nil {
		tags = []string{}
	}
	err := h.do(ctx, "POST", "/preauthkey", map[string]any{
		"user": userID, "reusable": false, "ephemeral": false,
		"expiration": expires.UTC().Format(time.RFC3339), "aclTags": tags,
	}, &r)
	return r.Key, err
}

func (h *HS) PreAuthKeys(ctx context.Context) ([]HSPreAuthKey, error) {
	var r struct {
		Keys []HSPreAuthKey `json:"preAuthKeys"`
	}
	err := h.do(ctx, "GET", "/preauthkey", nil, &r)
	return r.Keys, err
}

func (h *HS) ExpirePreAuthKey(ctx context.Context, id string) error {
	n, err := strconv.ParseUint(id, 10, 64)
	if err != nil {
		return &HSError{400, "bad key id"}
	}
	return h.do(ctx, "POST", "/preauthkey/expire", map[string]any{"id": strconv.FormatUint(n, 10)}, nil)
}

// Policy returns the stored policy JSON ("" if none).
func (h *HS) Policy(ctx context.Context) (string, error) {
	var r struct {
		Policy string `json:"policy"`
	}
	err := h.do(ctx, "GET", "/policy", nil, &r)
	// Before any policy is stored Headscale answers 404 or 500 "not found".
	if he, ok := err.(*HSError); ok && (he.Status == 404 || (he.Status == 500 && strings.Contains(he.Msg, "not found"))) {
		return "", nil
	}
	return r.Policy, err
}

func (h *HS) CheckPolicy(ctx context.Context, policy string) error {
	return h.do(ctx, "POST", "/policy/check", map[string]string{"policy": policy}, nil)
}

func (h *HS) SetPolicy(ctx context.Context, policy string) error {
	return h.do(ctx, "PUT", "/policy", map[string]string{"policy": policy}, nil)
}
