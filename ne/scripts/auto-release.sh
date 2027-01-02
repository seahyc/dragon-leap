#!/bin/bash
# Merging to main is the release: a launchd job on the release Mac runs this every few minutes. When
# main has changed something that ships in the app since the latest release, it runs the tests and
# then release.sh publish, and installed copies update themselves (Sparkle).
#
#   auto-release.sh install     load the job (com.seahyc.dragonleap.autorelease); run once per release Mac
#   auto-release.sh uninstall   remove it
#   auto-release.sh check       say what would be released, without releasing
#   auto-release.sh run         what the job runs
#
# It works in its own clone, never in your checkout. It runs here and not on a CI runner because the
# Developer ID session and the Sparkle key live in this Mac's login keychain, and a self-hosted runner
# on a public repository would run other people's pull requests next to them.
set -euo pipefail
export PATH=$HOME/.nvm/versions/node/current/bin:/opt/homebrew/bin:/usr/local/go/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin

REPO=seahyc/dragon-leap
LABEL=com.seahyc.dragonleap.autorelease
STATE=$HOME/Library/Caches/DragonLeap/auto-release
CLONE=$STATE/repo
LOG=$HOME/Library/Logs/DragonLeap-auto-release.log
PLIST=$HOME/Library/LaunchAgents/$LABEL.plist
SHIPPED=(bin lib ne ':(exclude)ne/README.md' ':(exclude)ne/Tests' ':(exclude)ne/scripts')

say() { echo "$(date '+%F %T') $*"; }
notify() { command -v kaypoh >/dev/null && kaypoh post --source dragonleap --title "$1" --message "$2" || true; }
project() { sed -n "s/^ *$1: *\"\{0,1\}\([0-9.]*\)\"\{0,1\}.*/\1/p" "$CLONE/ne/project.yml" | head -1; }

clone() {
  [ -d "$CLONE/.git" ] || git clone -q -c credential.helper='!gh auth git-credential' "https://github.com/$REPO.git" "$CLONE"
  git -C "$CLONE" fetch -q --tags --force origin main
  git -C "$CLONE" checkout -q -f -B main origin/main
}

# Sets LAST (latest released tag) and NEXT (version to release, empty when there is nothing to).
plan() {
  LAST=$(gh release view -R "$REPO" --json tagName -q .tagName)
  NEXT=
  git -C "$CLONE" diff --quiet "$LAST" HEAD -- "${SHIPPED[@]}" && return 0
  local declared=$(project MARKETING_VERSION) last=${LAST#v}
  if [ "$declared" != "$last" ] && [ "$(printf '%s\n%s\n' "$last" "$declared" | sort -V | tail -1)" = "$declared" ]; then
    NEXT=$declared   # project.yml was bumped (a minor or major release)
  else
    NEXT=${last%.*}.$((${last##*.} + 1))
  fi
}

signed_in() { defaults read com.apple.dt.Xcode DVTDeveloperAccountManagerAppleIDLists 2>/dev/null | grep -q '[Uu]sername\|identifier ='; }

# The tunnel extension is replaced only when its build number grows: refuse to ship tunnel changes without that.
tunnel_ok() {
  git -C "$CLONE" diff --quiet "$LAST" HEAD -- ne/Tunnel && return 0
  local was=$(git -C "$CLONE" show "$LAST:ne/project.yml" | sed -n 's/^ *CURRENT_PROJECT_VERSION: *"\{0,1\}\([0-9]*\).*/\1/p' | head -1)
  [ "$(project CURRENT_PROJECT_VERSION)" -gt "$was" ]
}

run() {
  mkdir -p "$STATE"
  # One at a time; a lock left by a reboot is taken over.
  if ! mkdir "$STATE/lock" 2>/dev/null; then
    kill -0 "$(cat "$STATE/lock/pid" 2>/dev/null)" 2>/dev/null && return 0
  fi
  echo $$ > "$STATE/lock/pid"; trap 'rm -rf "$STATE/lock"' EXIT
  clone; plan
  [ -n "$NEXT" ] || return 0
  # Export and notarization go through Xcode's Apple ID session. Without one, wait: say so once, count no try.
  if ! signed_in; then
    [ -e "$STATE/signed-out" ] && return 0
    say "Xcode has no Apple ID signed in: $NEXT waits"
    notify "DragonLeap $NEXT is waiting" "Sign in: Xcode > Settings > Apple Accounts. It then releases by itself."
    : > "$STATE/signed-out"
    return 0
  fi
  rm -f "$STATE/signed-out"
  local sha=$(git -C "$CLONE" rev-parse HEAD) tries=0
  [ "$(cut -d' ' -f1 "$STATE/failed" 2>/dev/null)" = "$sha" ] && tries=$(cut -d' ' -f2 "$STATE/failed")
  [ "$tries" -lt 3 ] || return 0   # three failures on one commit: wait for a new one (or rm "$STATE/failed")
  say "releasing $NEXT (${sha:0:7}, after $LAST)"
  if ! tunnel_ok; then
    say "ne/Tunnel changed but CURRENT_PROJECT_VERSION did not: not releasing"
    echo "$sha 3" > "$STATE/failed"
    notify "DragonLeap $NEXT not released" "The tunnel changed: bump CURRENT_PROJECT_VERSION in ne/project.yml."
    return 1
  fi
  if (cd "$CLONE" && bash ne/scripts/test.sh && python3 tests/test_tailnet.py && bash ne/scripts/release.sh publish "$NEXT"); then
    rm -f "$STATE/failed"
    say "released $NEXT"
    notify "DragonLeap $NEXT released" "Installed copies update themselves."
  else
    echo "$sha $((tries + 1))" > "$STATE/failed"
    say "release of $NEXT failed (try $((tries + 1)) of 3)"
    notify "DragonLeap $NEXT release failed" "See ~/Library/Logs/DragonLeap-auto-release.log"
    return 1
  fi
}

install() {
  mkdir -p "$STATE" "$HOME/Library/LaunchAgents"
  clone
  cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>$CLONE/ne/scripts/auto-release.sh</string><string>run</string></array>
<key>StartInterval</key><integer>600</integer>
<key>RunAtLoad</key><true/>
<key>LimitLoadToSessionType</key><string>Aqua</string>
<key>StandardOutPath</key><string>$LOG</string>
<key>StandardErrorPath</key><string>$LOG</string>
</dict></plist>
PL
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  echo "installed: $LABEL, every 10 minutes, log $LOG"
}

main() {
  case "${1:-}" in
    run) run ;;
    install) install ;;
    uninstall) launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true; rm -f "$PLIST" ;;
    check) mkdir -p "$STATE"; clone; plan; echo "latest $LAST; next: ${NEXT:-nothing to release}"
      signed_in || echo "Xcode has no Apple ID signed in: a release would wait" ;;
    *) sed -n '2,/^set /{/^#/p;}' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
}
main "$@"; exit
