#!/bin/bash
# Build a Developer ID-signed, notarized DragonLeap.app, and publish it so every installed copy
# updates itself (App/Updater.swift, Sparkle). Run on the Mac in the GUI session (codesign and the
# Sparkle key need the unlocked login keychain).
# Notarization goes through Xcode's own Apple ID session: no passwords here.
#
#   release.sh publish [version]   all of it: archive, notarize (waits), DMG + zip, signed appcast,
#                                  tag v<version>, GitHub release with all three (needs GH_TOKEN or gh login)
#   release.sh upload              archive, sign with Developer ID, send to Apple's notary service
#   release.sh fetch               once Apple has notarized it: export the stapled app, DMG and zip
#   release.sh appcast             sign and write appcast.xml for the zip made by fetch
#
# Versions: <version> (default: MARKETING_VERSION in project.yml) is what people see. The app's
# build, which Sparkle compares, is the commit count on main, so each release outranks the last.
# The tunnel's build (CURRENT_PROJECT_VERSION) changes only when the tunnel changes: then macOS
# swaps the extension during the update (the app installs updates only when the tunnel is quiet).
#
# Releases are built on a Mac that holds the Developer ID certificate, not on a CI runner.
set -euo pipefail
export PATH=/opt/homebrew/bin:/usr/local/go/bin:$PATH
NE=$(cd "$(dirname "$0")/.." && pwd)
REPO=seahyc/dragon-leap
OUT=${DL_RELEASE_DIR:-$HOME/Library/Caches/DragonLeap/release}
SPM=$HOME/Library/Caches/DragonLeap/spm
SPARKLE_BIN=$SPM/artifacts/sparkle/Sparkle/bin
ARCHIVE=$OUT/DragonLeap.xcarchive
VERSION=${2:-$(cd "$NE" && sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([0-9.]*\)"\{0,1\}.*/\1/p' project.yml | head -1)}
APP_BUILD=$((200 + $(git -C "$NE" rev-list --count HEAD)))   # offset: the public history starts afresh, builds must keep rising
mkdir -p "$OUT"
opts() { # $1 destination
  cat > "$OUT/export-$1.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>method</key><string>developer-id</string><key>destination</key><string>$1</string>
<key>signingStyle</key><string>automatic</string><key>teamID</key><string>93MG78A4J4</string></dict></plist>
PL
  echo "$OUT/export-$1.plist"
}
upload() {
  cd "$NE"; bash scripts/fetch-wireguardkit.sh >/dev/null; xcodegen -q
  rm -rf "$ARCHIVE"
  xcodebuild -project DragonLeap.xcodeproj -scheme DragonLeap -configuration Release -allowProvisioningUpdates \
    MARKETING_VERSION="$VERSION" APP_BUILD="$APP_BUILD" -clonedSourcePackagesDirPath "$SPM" \
    -archivePath "$ARCHIVE" archive 2>&1 | grep -E " error:|ARCHIVE (SUCC|FAIL)"
  xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$(opts upload)" -exportPath "$OUT/upload" \
    -allowProvisioningUpdates 2>&1 | grep -E "error|EXPORT|Upload|notar"
}
fetch() {
  rm -rf "$OUT/app"
  xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$OUT/app" 2>&1 | grep -E "error|EXPORT|notar|wait" || true
  APP="$OUT/app/DragonLeap.app"; [ -d "$APP" ] || { echo "not notarized yet"; return 1; }
  xcrun stapler validate "$APP"; spctl -a -vv "$APP"
  V=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
  rm -rf "$OUT/dmg" && mkdir -p "$OUT/dmg" && ditto "$APP" "$OUT/dmg/DragonLeap.app" && ln -s /Applications "$OUT/dmg/Applications"
  DMG="$OUT/DragonLeap-$V.dmg"; rm -f "$DMG"
  hdiutil create -quiet -volname "DragonLeap" -srcfolder "$OUT/dmg" -format UDZO "$DMG"
  # The DMG itself stays unsigned: the Developer ID certificate is cloud-managed by Xcode, and
  # Gatekeeper checks the notarized, stapled app inside it.
  # The zip is what the self-updater downloads.
  rm -rf "$OUT/feed" && mkdir -p "$OUT/feed"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/feed/DragonLeap-$V.zip"
  echo "$DMG"; echo "$OUT/feed/DragonLeap-$V.zip"
}
appcast() { # $1: version (tag v$1 holds the download)
  [ -x "$SPARKLE_BIN/generate_appcast" ] || { echo "Sparkle tools missing: build once (they come with the package)"; return 1; }
  # Signed with the EdDSA key in the login keychain (account dragonleap); never leaves it.
  "$SPARKLE_BIN/generate_appcast" --account dragonleap \
    --download-url-prefix "https://github.com/$REPO/releases/download/v$1/" \
    --link "https://github.com/$REPO" -o "$OUT/feed/appcast.xml" "$OUT/feed"
  grep -q "sparkle:edSignature" "$OUT/feed/appcast.xml" || { echo "appcast not signed"; return 1; }
  echo "$OUT/feed/appcast.xml"
}
case "${1:-}" in
  upload) upload ;;
  fetch) fetch ;;
  appcast) appcast "$VERSION" ;;
  publish)
    [ -z "$(git -C "$NE" status --porcelain)" ] || { echo "uncommitted changes: release from a clean checkout"; exit 1; }
    echo "releasing $VERSION (app build $APP_BUILD, tunnel build $(sed -n 's/^ *CURRENT_PROJECT_VERSION: *"\{0,1\}\([0-9]*\).*/\1/p' "$NE/project.yml"))"
    upload
    for i in $(seq 1 90); do fetch >/dev/null 2>&1 && break; [ "$i" = 90 ] && { echo "notarization took over 45 min"; exit 1; }; sleep 30; done
    fetch >/dev/null
    appcast "$VERSION"
    git -C "$NE" tag -f "v$VERSION" && git -C "$NE" push -f origin "v$VERSION"
    FILES=("$OUT/DragonLeap-$VERSION.dmg" "$OUT/feed/DragonLeap-$VERSION.zip" "$OUT/feed/appcast.xml")
    if gh release view "v$VERSION" -R "$REPO" >/dev/null 2>&1; then
      gh release upload "v$VERSION" -R "$REPO" --clobber "${FILES[@]}"
    else
      gh release create "v$VERSION" -R "$REPO" --title "DragonLeap $VERSION" --generate-notes "${FILES[@]}"
    fi
    echo "published v$VERSION: installed copies pick it up within six hours" ;;
  *) sed -n 2,13p "$0"; exit 2 ;;
esac
