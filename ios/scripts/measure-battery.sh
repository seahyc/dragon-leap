#!/bin/bash
# Compare the phone's power profiles on whatever network it is on now, from anywhere, through the
# control plane: no cable needed once the build with telemetry is installed.
#
#   ios/scripts/measure-battery.sh [minutes per stretch, default 45] [device, default iphone]
#
# Runs four stretches on the current network type: baseline parked, baseline carrying, saver parked,
# saver carrying (carrying = on-demand on for this network type), then puts back the on-demand and power
# settings it found and prints `dragonctl --device NAME battery` for the whole run. Leave the phone
# unplugged and idle (screen off) while it runs; a stretch spent charging shows no battery figure.
set -euo pipefail
MIN=${1:-45}; DEV=${2:-iphone}
DC=${DRAGONCTL:-$(cd "$(dirname "$0")/../.." && pwd)/bin/dragonctl}
st() { "$DC" --device "$DEV" status --json; }
field() { python3 -c "import json,sys; s=json.load(sys.stdin).get('status') or {}; print(eval(sys.argv[1]))" "$1"; }

S=$(st)
NET=$(echo "$S" | field "s.get('network')")
[ "$NET" = cellular ] || [ "$NET" = wifi ] || { echo "the phone is on '$NET'; needs cellular or wifi" >&2; exit 1; }
CELL=$(echo "$S" | field "'on' if (s.get('on_demand') or {}).get('cellular') else 'off'")
WIFI=$(echo "$S" | field "'on' if (s.get('on_demand') or {}).get('wifi') else 'off'")
POWER=$(echo "$S" | field "s.get('power') or 'saver'")
START=$(date +%s)
restore() { "$DC" --device "$DEV" on-demand cellular "$CELL" wifi "$WIFI" >/dev/null || true; "$DC" --device "$DEV" power "$POWER" >/dev/null || true; }
trap restore EXIT
echo "on $NET; found on-demand cellular $CELL, wifi $WIFI, power $POWER; $MIN min per stretch"
for power in baseline saver; do
  for carry in off on; do
    "$DC" --device "$DEV" power "$power" >/dev/null
    "$DC" --device "$DEV" on-demand "$NET" "$carry" >/dev/null
    echo "$(date +%H:%M) $power, tunnel $([ $carry = on ] && echo carrying || echo parked)"
    sleep $((MIN * 60))
    now=$(st | field "s.get('network')")
    [ "$now" = "$NET" ] || echo "  note: the phone moved to $now during this stretch; that stretch is split in the report"
  done
done
restore; trap - EXIT
HOURS=$(python3 -c "print(($(date +%s) - $START) / 3600 + 0.05)")
"$DC" --device "$DEV" battery --hours "$HOURS"
