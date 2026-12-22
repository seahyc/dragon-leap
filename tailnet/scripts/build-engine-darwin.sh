#!/bin/sh
# Build the pinned Tailscale engine for macOS from source. Tailscale publishes release tarballs
# for Linux only, so the macOS engine is compiled from the pinned tag (BSD-3-Clause). The Go
# module proxy and checksum database verify the source; the printed sha256 values are of the
# binaries this toolchain produced (the build is not bit-for-bit reproducible across toolchains).
# Usage: scripts/build-engine-darwin.sh [--arch arm64|amd64] OUTDIR
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
. "$here/engine.lock"
arch=arm64
if [ "${1:-}" = "--arch" ]; then arch=$2; shift 2; fi
out=${1:?usage: build-engine-darwin.sh [--arch arm64|amd64] OUTDIR}
mkdir -p "$out"
work=$(mktemp -d); trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT   # Go's module cache is read-only
export GOPATH="$work/gopath" GOMODCACHE="$work/mod" GOOS=darwin GOARCH=$arch CGO_ENABLED=0 GOFLAGS=-trimpath
go install "tailscale.com/cmd/tailscaled@v$TAILSCALE_VERSION" "tailscale.com/cmd/tailscale@v$TAILSCALE_VERSION"
bin="$work/gopath/bin/darwin_$arch"
[ -x "$bin/tailscaled" ] || bin="$work/gopath/bin"
install -m755 "$bin/tailscaled" "$out/dragond-engine"
install -m755 "$bin/tailscale" "$out/dragond-engine-cli"
echo "ok: tailscale $TAILSCALE_VERSION (darwin/$arch) in $out"
( cd "$out" && shasum -a 256 dragond-engine dragond-engine-cli 2>/dev/null || sha256sum dragond-engine dragond-engine-cli )
