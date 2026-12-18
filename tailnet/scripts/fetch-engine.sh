#!/bin/sh
# Download the pinned Headscale and Tailscale engine binaries into a directory and verify
# their sha256 against engine.lock. Usage: scripts/fetch-engine.sh [--arch amd64|arm64] OUTDIR
# Writes OUTDIR/headscale, OUTDIR/dragond-engine (tailscaled) and OUTDIR/dragond-engine-cli (tailscale).
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
arch=$(uname -m); case "$arch" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; esac
if [ "${1:-}" = "--arch" ]; then arch=$2; shift 2; fi
out=${1:?usage: fetch-engine.sh [--arch amd64|arm64] OUTDIR}
# shellcheck disable=SC1091
. "$here/engine.lock"
eval "hs_sha=\$HEADSCALE_SHA256_linux_$arch"; eval "ts_sha=\$TAILSCALE_SHA256_linux_$arch"
[ -n "$hs_sha" ] && [ -n "$ts_sha" ] || { echo "no pin for linux/$arch" >&2; exit 1; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$out"
curl -fsSL -o "$tmp/headscale" "https://github.com/juanfont/headscale/releases/download/v$HEADSCALE_VERSION/headscale_${HEADSCALE_VERSION}_linux_$arch"
echo "$hs_sha  $tmp/headscale" | sha256sum -c - >/dev/null || { echo "headscale checksum mismatch" >&2; exit 1; }
curl -fsSL -o "$tmp/ts.tgz" "https://pkgs.tailscale.com/stable/tailscale_${TAILSCALE_VERSION}_$arch.tgz"
echo "$ts_sha  $tmp/ts.tgz" | sha256sum -c - >/dev/null || { echo "tailscale checksum mismatch" >&2; exit 1; }
tar -xzf "$tmp/ts.tgz" -C "$tmp"
d="$tmp/tailscale_${TAILSCALE_VERSION}_$arch"
install -m755 "$tmp/headscale" "$out/headscale"
install -m755 "$d/tailscaled" "$out/dragond-engine"
install -m755 "$d/tailscale" "$out/dragond-engine-cli"
echo "ok: headscale $HEADSCALE_VERSION, engine $TAILSCALE_VERSION ($arch) in $out"
