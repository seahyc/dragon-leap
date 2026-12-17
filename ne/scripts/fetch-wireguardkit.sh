#!/bin/bash
# Fetch WireGuardKit (wireguard-apple) at a pinned commit into ne/Vendor/wireguard-apple.
#
# Why not a remote Swift package: upstream's Package.swift says swift-tools-version 5.3 but uses
# .macOS(.v12)/.iOS(.v15), which current SwiftPM (Xcode 27) rejects ("'v12' is unavailable").
# Two small patches, both idempotent:
#  1. raise the tools version to 5.5, where .v12/.v15 exist;
#  2. WireGuardKitC.h uses u_int32_t/u_char without including <sys/types.h>, which Xcode 27's
#     explicit modules reject ("declaration of 'u_int32_t' must be imported ...").
set -euo pipefail
REV=2fec12a6e1f6e3460b6ee483aa00ad29cddadab1
DIR="$(cd "$(dirname "$0")/.." && pwd)/Vendor/wireguard-apple"
if [ "$(git -C "$DIR" rev-parse HEAD 2>/dev/null || true)" != "$REV" ]; then
  rm -rf "$DIR"
  git clone --quiet https://github.com/WireGuard/wireguard-apple.git "$DIR"
  git -C "$DIR" -c advice.detachedHead=false checkout --quiet "$REV"
fi
sed -i '' '1s|^// swift-tools-version:5.3$|// swift-tools-version:5.5|' "$DIR/Package.swift"
H="$DIR/Sources/WireGuardKitC/WireGuardKitC.h"
grep -q '^#include <sys/types.h>' "$H" || sed -i '' 's|^#include "key.h"$|#include <sys/types.h>\
#include "key.h"|' "$H"
# 3. A tunnel inside a tunnel (ne/Go): our Go files, the few lines in api-apple.go that use them, and a
#    wireguard-go recent enough for its userspace network stack to build with current Go.
GO="$(cd "$(dirname "$0")/.." && pwd)/Go"
BRIDGE="$DIR/Sources/WireGuardKitGo"
git -C "$DIR" checkout --quiet -- Sources/WireGuardKitGo
git -C "$DIR" apply "$GO/api-apple.patch"
cp "$GO"/via.go "$GO"/via_test.go "$BRIDGE/"
cp "$GO/go.mod.vendor" "$BRIDGE/go.mod"
cp "$GO/go.sum.vendor" "$BRIDGE/go.sum"
echo "WireGuardKit at $REV in $DIR"
