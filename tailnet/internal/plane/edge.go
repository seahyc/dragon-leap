package plane

import (
	"context"
	"crypto/tls"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"path"
	"strings"
	"time"
)

// controlPaths are the only Headscale paths clients need. Everything else (/api, /metrics,
// /debug, /swagger, the web registration pages) is never proxied.
var controlPaths = []string{"/key", "/ts2021", "/derp", "/bootstrap-dns", "/generate_204"}

// cleanControlRequest rejects anything that could name a different path once the backend
// decodes or cleans it: escapes, dot segments, semicolons, backslashes, doubled slashes.
func cleanControlRequest(u *url.URL) bool {
	if u.RawPath != "" || strings.ContainsAny(u.Path, ";\\") || strings.Contains(u.Path, "//") {
		return false
	}
	return path.Clean(u.Path) == strings.TrimSuffix(u.Path, "/") || u.Path == "/"
}

func isControlPath(p string) bool {
	for _, c := range controlPaths {
		if p == c || strings.HasPrefix(p, c+"/") {
			return true
		}
	}
	return false
}

// Edge builds the public handler: product API and MCP on /v1 and /mcp, the Tailscale control
// protocol and DERP proxied to the loopback Headscale, everything else 404.
func Edge(c *Config, api http.Handler) http.Handler {
	target, _ := url.Parse("http://" + c.Headscale.Listen)
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.FlushInterval = -1 // stream; the control protocol and DERP are long-lived
	proxy.ErrorHandler = func(w http.ResponseWriter, r *http.Request, err error) {
		http.Error(w, "control core unavailable", http.StatusBadGateway)
	}
	mux := http.NewServeMux()
	mux.Handle("/v1/", api)
	mux.Handle("/mcp", api)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if isControlPath(r.URL.Path) && cleanControlRequest(r.URL) {
			proxy.ServeHTTP(w, r)
			return
		}
		http.NotFound(w, r)
	})
	return mux
}

// Serve runs the edge until ctx ends.
func Serve(ctx context.Context, c *Config, h http.Handler) error {
	srv := &http.Server{
		Addr: c.Server.Listen, Handler: h,
		ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 120 * time.Second,
		// HTTP/1.1 only: the control protocol and DERP upgrade the connection.
		TLSNextProto: map[string]func(*http.Server, *tls.Conn, http.Handler){},
		TLSConfig:    &tls.Config{MinVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1"}},
	}
	go func() {
		<-ctx.Done()
		sc, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		srv.Shutdown(sc)
	}()
	var err error
	if c.Server.TLSCertFile != "" {
		log.Printf("dragonplane: serving https on %s", c.Server.Listen)
		err = srv.ListenAndServeTLS(c.Server.TLSCertFile, c.Server.TLSKeyFile)
	} else {
		log.Printf("dragonplane: serving plain http on %s (TLS must be terminated in front of it)", c.Server.Listen)
		err = srv.ListenAndServe()
	}
	if err == http.ErrServerClosed {
		return nil
	}
	return err
}
