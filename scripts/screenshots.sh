#!/usr/bin/env bash
# Render README screenshots from view/index.html with headless Chrome (2x for sharp text on GitHub).
#   ./scripts/screenshots.sh
set -euo pipefail
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PAGE="file://$ROOT/view/index.html"
OUT="$ROOT/docs/images"
mkdir -p "$OUT"
shot() {  # name section height
  "$CHROME" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=2 \
    --user-data-dir="${TMPDIR:-/tmp}/wf-chrome-profile" \
    --window-size=1180,"$3" --virtual-time-budget=4000 --screenshot="$OUT/$1" "$PAGE?only=$2" >/dev/null 2>&1
  echo "  docs/images/$1"
}
shot 01-wins.png wins 470
shot 02-labor-cost.png cost 860
shot 03-overtime-vacancy.png people 520
shot 04-payroll-to-ledger.png ledger 1720
shot 05-run-log.png ops 640
