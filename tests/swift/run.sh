#!/bin/bash
# Pure-logic Swift tests (no Xcode project needed). macOS only.
set -euo pipefail
cd "$(dirname "$0")/../.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# main.swift must be the file with top-level code
cp tests/swift/PacketPolicyTests.swift "$T/main.swift"
swiftc -O -o "$T/packet" ne/App/PacketPolicy.swift "$T/main.swift"
"$T/packet"
cp tests/swift/SelectionTests.swift "$T/main.swift"
swiftc -O -o "$T/selection" ne/App/Selection.swift "$T/main.swift"
"$T/selection"
cp tests/swift/EndpointFamilyTests.swift "$T/main.swift"
swiftc -O -o "$T/family" ne/App/EndpointFamily.swift "$T/main.swift"
"$T/family"
# dragonctl must parse with macOS's own bash 3.2 (the app's copy is what agents run)
/bin/bash -n bin/dragonctl && echo "dragonctl: parses with $(/bin/bash -c 'echo $BASH_VERSION')"
