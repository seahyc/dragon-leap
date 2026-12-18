// dragonplane: the DragonLeap tailnet control plane.
//
//	dragonplane serve        --config /etc/dragonleap/plane.toml
//	dragonplane config check --config ...      validate and exit
//	dragonplane config show  --config ...      print the effective config (no secrets live in it)
//	dragonplane token create --config ... --name NAME (--preset admin|agent-read|agent-propose | --scopes a,b) [--account A]
//	dragonplane token list   --config ...
//	dragonplane version
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/seahyc/dragon-leap/tailnet/internal/plane"
)

const defaultConfig = "/etc/dragonleap/plane.toml"

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	switch os.Args[1] {
	case "serve":
		serve(os.Args[2:])
	case "config":
		if len(os.Args) < 3 {
			usage()
		}
		configCmd(os.Args[2], os.Args[3:])
	case "token":
		if len(os.Args) < 3 {
			usage()
		}
		tokenCmd(os.Args[2], os.Args[3:])
	case "version":
		fmt.Println("dragonplane", plane.Version)
	default:
		usage()
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: dragonplane serve|config check|config show|token create|token list|version [--config FILE]")
	os.Exit(2)
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, "dragonplane:", err)
	os.Exit(1)
}

func load(fs *flag.FlagSet, args []string) (*plane.Config, *flag.FlagSet) {
	path := fs.String("config", defaultConfig, "config file")
	fs.Parse(args)
	cfg, err := plane.LoadConfig(*path)
	if err != nil {
		fail(err)
	}
	return &cfg, fs
}

func configCmd(sub string, args []string) {
	fs := flag.NewFlagSet("config", flag.ExitOnError)
	cfg, _ := load(fs, args)
	switch sub {
	case "check":
		if err := plane.VerifyBinary(cfg.Headscale.Binary, cfg.Headscale.SHA256); err != nil {
			fail(err)
		}
		fmt.Println("config ok")
	case "show":
		fmt.Print(cfg.Redacted())
	default:
		usage()
	}
}

func tokenCmd(sub string, args []string) {
	fs := flag.NewFlagSet("token", flag.ExitOnError)
	name := fs.String("name", "", "token name")
	preset := fs.String("preset", "", "admin, agent-read or agent-propose")
	scopes := fs.String("scopes", "", "comma-separated scopes")
	account := fs.String("account", "", "limit the token to one account")
	cfg, _ := load(fs, args)
	st, err := plane.OpenStore(cfg.StateDir)
	if err != nil {
		fail(err)
	}
	switch sub {
	case "create":
		sc := splitCSV(*scopes)
		if *preset != "" {
			p, ok := plane.Presets[*preset]
			if !ok {
				fail(fmt.Errorf("unknown preset %q", *preset))
			}
			sc = p
		}
		if len(sc) == 0 {
			fail(fmt.Errorf("give --preset or --scopes"))
		}
		tok, secret, err := st.CreateToken(*name, sc, *account)
		if err != nil {
			fail(err)
		}
		st.Audit(plane.AuditEvent{Actor: "cli", Action: "token.create", Target: tok.Name, Reason: "created offline", OK: true})
		// The secret is printed once, to stdout only.
		fmt.Println(secret)
		fmt.Fprintf(os.Stderr, "token %s (%s) created; store the secret in a 0600 file, it is not recoverable\n", tok.ID, tok.Name)
	case "list":
		ts, err := st.Tokens()
		if err != nil {
			fail(err)
		}
		for _, t := range ts {
			fmt.Printf("%s\t%s\t%s\t%s\n", t.ID, t.Name, t.Account, strings.Join(t.Scopes, ","))
		}
	default:
		usage()
	}
}

func splitCSV(s string) []string {
	var out []string
	for _, p := range strings.Split(s, ",") {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

func serve(args []string) {
	fs := flag.NewFlagSet("serve", flag.ExitOnError)
	cfg, _ := load(fs, args)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	st, err := plane.OpenStore(cfg.StateDir)
	if err != nil {
		fail(err)
	}
	sup := plane.NewSupervisor(cfg)
	if err := plane.VerifyBinary(cfg.Headscale.Binary, cfg.Headscale.SHA256); err != nil {
		fail(err)
	}
	if err := sup.WriteConfigs(); err != nil {
		fail(err)
	}
	go sup.Run(ctx)
	hs := plane.NewHS(cfg.Headscale.Listen, sup.APIKey)
	srv := plane.NewServer(cfg, st, hs, sup)
	go func() { // bring the policy to a known default-deny state as soon as the core is up
		for ctx.Err() == nil {
			if sup.Up() {
				if err := srv.ReconcilePolicy(ctx); err != nil {
					log.Printf("policy reconcile: %v", err)
				} else {
					log.Printf("policy reconciled")
					return
				}
			}
			select {
			case <-ctx.Done():
			case <-time.After(2 * time.Second):
			}
		}
	}()
	if err := plane.Serve(ctx, cfg, plane.Edge(cfg, srv.Routes())); err != nil {
		fail(err)
	}
}
