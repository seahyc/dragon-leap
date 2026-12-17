#!/usr/bin/env bash
# Render each composition here to ../<name>.png at 2x with headless Chrome (needs network for web fonts).
set -euo pipefail
cd "$(dirname "$0")"
for f in "${@:-*.html}"; do
  for f2 in $f; do
    n=${f2%.html}
    w=$(grep -o 'body { width:[0-9]*px; height:[0-9]*px' "$f2" | grep -o '[0-9]*' | sed -n 1p)
    h=$(grep -o 'body { width:[0-9]*px; height:[0-9]*px' "$f2" | grep -o '[0-9]*' | sed -n 2p)
    "${CHROME:-google-chrome}" --headless=new --user-data-dir="$(mktemp -d)" --no-first-run --disable-gpu --hide-scrollbars --force-device-scale-factor=2 \
      --virtual-time-budget=8000 --window-size="$w,$h" --screenshot="$PWD/../$n.png" "file://$PWD/$f2" 2>/dev/null
    echo "../$n.png"
  done
done
