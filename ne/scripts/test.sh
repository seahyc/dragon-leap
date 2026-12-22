#!/bin/bash
# Everything that can be tested without installing: the CLI, the chain rules, and real tunnels
# inside tunnels in one process (Go).
set -euo pipefail
NE=$(cd "$(dirname "$0")/.." && pwd)
python3 "$NE/../tests/test_engine.py"
(cd "$NE/../controlplane" && node --test server.test.mjs)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
swiftc "$NE/Shared/Chain.swift" "$NE/Tests/chain_test.swift" -o "$T/chain" && "$T/chain"
swiftc "$NE/../ios/Shared/Plan.swift" "$NE/../ios/Shared/Power.swift" "$NE/../ios/Shared/Commands.swift" "$NE/../ios/Shared/Models.swift" "$NE/../ios/Shared/Vault.swift" "$NE/../ios/Shared/Telemetry.swift" "$NE/../ios/Tests/plan/main.swift" -o "$T/plan" && "$T/plan"
bash "$NE/scripts/fetch-wireguardkit.sh" >/dev/null
(cd "$NE/Vendor/wireguard-apple/Sources/WireGuardKitGo" && go test -count=1 ./...)
