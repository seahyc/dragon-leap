#!/bin/bash
# Everything that can be tested without installing: the CLI, the chain rules, and real tunnels
# inside tunnels in one process (Go).
set -euo pipefail
NE=$(cd "$(dirname "$0")/.." && pwd)
python3 "$NE/../tests/test_engine.py"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
swiftc "$NE/Shared/Chain.swift" "$NE/Tests/chain_test.swift" -o "$T/chain" && "$T/chain"
bash "$NE/scripts/fetch-wireguardkit.sh" >/dev/null
(cd "$NE/Vendor/wireguard-apple/Sources/WireGuardKitGo" && go test -count=1 ./...)
