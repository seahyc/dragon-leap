#!/bin/bash
# Hands-off comparison over normal use: alternate the phone's power profile (baseline, saver) every
# period, on whatever network it is on. Only the power profile changes; on-demand is left alone.
# Ends on saver. Read the result with `dragonctl --device NAME battery --hours H`.
#
#   ios/scripts/rotate-power.sh [hours, default 48] [minutes per period, default 60] [device, default iphone]
set -uo pipefail
HOURS=${1:-48}; MIN=${2:-60}; DEV=${3:-iphone}
DC=${DRAGONCTL:-$(cd "$(dirname "$0")/../.." && pwd)/bin/dragonctl}
trap '"$DC" --device "$DEV" power saver >/dev/null || true' EXIT
trap 'exit 0' INT TERM
END=$(($(date +%s) + HOURS * 3600)); i=0
while [ "$(date +%s)" -lt "$END" ]; do
  power=baseline; [ $((i % 2)) = 1 ] && power=saver
  "$DC" --device "$DEV" power "$power" >/dev/null && echo "$(date '+%d %H:%M') $power" || echo "$(date '+%d %H:%M') could not set $power"
  sleep $((MIN * 60)) & wait $!
  i=$((i + 1))
done
