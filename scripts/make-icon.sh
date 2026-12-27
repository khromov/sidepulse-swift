#!/bin/sh
# Renders Resources/AppIcon.svg into Resources/AppIcon.icns, which is committed so
# that builds need no SVG renderer. Needs Google Chrome.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
CHROME=${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

SET="$TMP/AppIcon.iconset"
mkdir "$SET"
"$CHROME" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=1 \
    --user-data-dir="$TMP/chrome" --default-background-color=00000000 --window-size=1024,1024 \
    --screenshot="$TMP/icon.png" "file://$ROOT/Resources/AppIcon.svg" 2>/dev/null
# No 16 or 32 px bitmaps: macOS rejects their blurry edges as an icon shape and
# puts a black tile behind them, but it scales the larger ones down cleanly.
for size in 128 256 512; do
    sips -z $size $size "$TMP/icon.png" --out "$SET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z $double $double "$TMP/icon.png" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o "$ROOT/Resources/AppIcon.icns"
echo "Wrote $ROOT/Resources/AppIcon.icns"
