#!/bin/bash
# Renders tools/og.html into src/assets/og.png, the 1200 × 630 link preview image, with Google Chrome.
# The page gets the home page's hero, blueprint and all, as build.py makes it for the README, on the page's
# own background, cropped to its boards and cables (hero.OG_VIEWBOX).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
page=$(mktemp "$here/og-render.XXXXXX")
trap 'rm -f "$page"' EXIT
python3 - "$here/og.html" "$page" <<'PY'
import pathlib, sys
sys.dont_write_bytecode = True
sys.path.insert(0, str(pathlib.Path(sys.argv[1]).parent.parent))
import build
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
art = build.readme_drawing("dark", "#0e0f11", build.hero.OG_VIEWBOX)
art = art.removeprefix('<?xml version="1.0" encoding="UTF-8"?>\n')
pathlib.Path(sys.argv[2]).write_text(text.replace("<!-- build:hero -->", art), encoding="utf-8")
PY
mv "$page" "$page.html"
trap 'rm -f "$page.html"' EXIT
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --disable-gpu --hide-scrollbars \
  --force-device-scale-factor=1 --window-size=1200,630 --allow-file-access-from-files --virtual-time-budget=2000 \
  --screenshot="$here/../src/assets/og.png" "file://$page.html" >/dev/null 2>&1
sips -g pixelWidth -g pixelHeight "$here/../src/assets/og.png" | tail -2
