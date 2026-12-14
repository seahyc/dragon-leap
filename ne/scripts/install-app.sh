#!/bin/bash
# Build and install the menu bar app without touching the tunnel extension (same tunnel build as
# installed, so sysextd keeps the running one and the tunnel stays up). Safe over SSH.
#
#   install-app.sh            build from this checkout, install, restart the app
set -euo pipefail
export PATH=/opt/homebrew/bin:/usr/local/go/bin:$PATH
NE=$(cd "$(dirname "$0")/.." && pwd)
APP=/Applications/DragonLeap.app
DD=${TMPDIR:-/tmp}/dragonleap-build
EXT=Contents/Library/SystemExtensions/com.seahyc.dragonleap.tunnel.systemextension/Contents/Info.plist
HAVE=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$APP/$EXT" 2>/dev/null || echo 1)
cd "$NE"
bash scripts/fetch-wireguardkit.sh >/dev/null
xcodegen -q
# App build: commits on main, plus ".1" for a local build, so the next release (a higher count)
# replaces it through the self-updater but a release of the same commit doesn't.
APP_BUILD="$((100 + $(git -C "$NE" rev-list --count HEAD))).1"
xcodebuild -project DragonLeap.xcodeproj -scheme DragonLeap -configuration Debug -allowProvisioningUpdates \
  CURRENT_PROJECT_VERSION="$HAVE" APP_BUILD="$APP_BUILD" -derivedDataPath "$DD" \
  -clonedSourcePackagesDirPath "$HOME/Library/Caches/DragonLeap/spm" build 2>&1 | grep -E "error:|BUILD (SUCC|FAIL)" || true
NEW="$DD/Build/Products/Debug/DragonLeap.app"
[ -d "$NEW" ] && codesign --verify --deep --strict "$NEW" || { echo "build failed or unsigned"; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$NEW/$EXT")" = "$HAVE" ] || { echo "tunnel build differs; approve the new extension in System Settings"; exit 1; }
launchctl bootout "gui/$(id -u)/com.seahyc.dragonleap.app" 2>/dev/null || true
for _ in $(seq 1 20); do pgrep -f "$APP/Contents/MacOS/DragonLeap" >/dev/null || break; sleep 0.5; done
rm -rf "$APP" && ditto "$NEW" "$APP" && rm -rf "$DD"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.seahyc.dragonleap.app.plist"
echo "installed: app $(git -C "$NE" rev-parse --short HEAD) (build $APP_BUILD), tunnel build $HAVE unchanged"
