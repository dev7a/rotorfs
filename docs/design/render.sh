#!/usr/bin/env bash
# Renders every artboard listed in canvas.json to renders/<Artboard>.png at 2x.
# Run it after gen_screens.py so the previews match the artboard sources.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT

xcrun swiftc -swift-version 5 "$DIR/render.swift" \
  -framework WebKit -o "$BUILD/render"

mkdir -p "$DIR/renders"

# Build the work list first. A process substitution would hide a failure here,
# leaving a stale preview behind an exit status of 0.
MANIFEST="$BUILD/artboards.tsv"
python3 - "$DIR/canvas.json" >"$MANIFEST" <<'PY'
import json
import sys

# Each artboard renders to its own name, so adding one to canvas.json is
# enough: renders/<Artboard>.png follows without a table to keep in step.
with open(sys.argv[1]) as handle:
    canvas = json.load(handle)

for artboard in canvas["artboards"]:
    file = artboard["file"]
    if not file.endswith(".dc.html"):
        raise SystemExit(f"{file} is not an artboard")
    name = file[: -len(".dc.html")]
    print(f"{file}\t{artboard['w']}\t{artboard['h']}\t{name}")
PY

if [ ! -s "$MANIFEST" ]; then
  echo "canvas.json lists no artboards to render" >&2
  exit 1
fi

while IFS=$'\t' read -r file width height name; do
  "$BUILD/render" "$DIR/$file" "$width" "$height" "$DIR/renders/$name.png"
  # macOS writes an eXIf chunk into every PNG; it changes nothing on screen.
  python3 "$DIR/../../script/strip_png_metadata.py" "$DIR/renders/$name.png"
done <"$MANIFEST"
