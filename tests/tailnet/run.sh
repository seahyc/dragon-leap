#!/bin/sh
# Two-node (and more) tailnet integration test. Everything runs in Docker containers with
# their own network namespaces: it never touches this host's interfaces, routes, DNS or any
# Tailscale install. Needs docker, go, openssl, curl. Usage: tests/tailnet/run.sh [--keep]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cache=${DRAGONLEAP_IT_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/dragonleap-it}
mkdir -p "$cache/engine" "$cache/bin"
[ -x "$cache/engine/headscale" ] || "$repo/tailnet/scripts/fetch-engine.sh" "$cache/engine"
(cd "$repo/tailnet" && CGO_ENABLED=0 go build -o "$cache/bin/dragonplane" ./cmd/dragonplane \
  && CGO_ENABLED=0 go build -o "$cache/bin/dragond" ./cmd/dragond)
docker build -q -t dragonleap-it:1 "$here" >/dev/null
exec python3 -I "$here/integration.py" --repo "$repo" --cache "$cache" "$@"
