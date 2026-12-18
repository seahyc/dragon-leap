// dragond: the DragonLeap device daemon.
//
//	dragond run    --config /etc/dragonleap/dragond.toml
//	dragond config check --config ...
//	dragond status [--json] [--socket PATH]   ask a running dragond
//	dragond version
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"runtime"
	"syscall"
	"time"

	"github.com/seahyc/dragon-leap/tailnet/internal/dragond"
)

const defaultConfig = "/etc/dragonleap/dragond.toml"

func fail(err error) {
	fmt.Fprintln(os.Stderr, "dragond:", err)
	os.Exit(1)
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: dragond run|config check|status|version [--config FILE]")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "run":
		run(os.Args[2:])
	case "config":
		fs := flag.NewFlagSet("config", flag.ExitOnError)
		path := fs.String("config", defaultConfig, "config file")
		fs.Parse(os.Args[3:])
		if _, err := dragond.LoadConfig(*path); err != nil {
			fail(err)
		}
		fmt.Println("config ok")
	case "status":
		status(os.Args[2:])
	case "version":
		fmt.Println("dragond", dragond.Version)
	default:
		fmt.Fprintln(os.Stderr, "unknown command", os.Args[1])
		os.Exit(2)
	}
}

func run(args []string) {
	fs := flag.NewFlagSet("run", flag.ExitOnError)
	path := fs.String("config", defaultConfig, "config file")
	fs.Parse(args)
	cfg, err := dragond.LoadConfig(*path)
	if err != nil {
		fail(err)
	}
	foreign := dragond.LiveForeign(cfg.StateDir + "/engine/ts.sock")
	if runtime.GOOS == "darwin" && cfg.Engine.Mode == "tun" {
		fail(fmt.Errorf("engine.mode=tun is not available on macOS yet: use auto or userspace"))
	}
	mode, note, err := dragond.ResolveMode(cfg.Engine.Mode, foreign, os.Geteuid() == 0, dragond.HaveTunDevice())
	if err != nil {
		fail(err)
	}
	co := dragond.Coexistence{ForeignTailscale: len(foreign) > 0, Evidence: foreign, Mode: mode, Note: note}
	if co.Evidence == nil {
		co.Evidence = []string{}
	}
	if note != "" {
		fmt.Fprintln(os.Stderr, "dragond:", note)
	}
	d := dragond.NewDaemon(&cfg, mode, co)
	api := dragond.NewAPI(d)
	l, err := api.Listen()
	if err != nil {
		fail(err)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	go d.Engine().Run(ctx)
	go d.Prober(ctx)
	if al, err := api.ListenAgent(); err != nil {
		fail(err)
	} else if al != nil {
		go api.Serve(ctx, al, true)
	}
	if err := api.Serve(ctx, l, false); err != nil {
		fail(err)
	}
	time.Sleep(500 * time.Millisecond)
}

func status(args []string) {
	fs := flag.NewFlagSet("status", flag.ExitOnError)
	sock := fs.String("socket", "/run/dragonleap/dragond.sock", "dragond socket")
	asJSON := fs.Bool("json", false, "print the JSON status")
	fs.Parse(args)
	hc := &http.Client{Timeout: 15 * time.Second, Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", *sock)
		}}}
	resp, err := hc.Get("http://dragond/v1/status")
	if err != nil {
		fail(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if *asJSON {
		fmt.Println(string(b))
		return
	}
	var st dragond.Status
	if json.Unmarshal(b, &st) != nil {
		fail(fmt.Errorf("unexpected answer: %s", b))
	}
	fmt.Printf("%s: %s\n", st.Health, st.Detail)
	if st.FailingLayer != nil {
		fmt.Printf("failing layer: %s\nfix: %s\n", *st.FailingLayer, *st.SuggestedFix)
	}
}
