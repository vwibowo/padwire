#!/bin/sh
set -eu

PROJECT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ICON_DIR="$PROJECT_DIR/macOS/DeskWeaveMac/Resources"
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

if ! command -v rsvg-convert >/dev/null 2>&1; then
  echo "rsvg-convert is required to regenerate the Mac icons." >&2
  exit 1
fi

for size in 16 32 64 128 256 512 1024; do
  rsvg-convert -w "$size" -h "$size" "$PROJECT_DIR/assets/padwire-icon.svg" \
    -o "$TEMP_DIR/$size.png"
done
cp "$TEMP_DIR/1024.png" "$PROJECT_DIR/assets/padwire-icon.png"
rsvg-convert -w 72 -h 72 "$PROJECT_DIR/assets/padwire-menu.svg" \
  -o "$ICON_DIR/PadWireMenu.png"

python3 - "$TEMP_DIR" "$ICON_DIR/PadWire.icns" <<'PY'
import pathlib
import struct
import sys

source = pathlib.Path(sys.argv[1])
target = pathlib.Path(sys.argv[2])
parts = []
for size, kind in [
    (16, b"icp4"), (32, b"icp5"), (64, b"icp6"),
    (128, b"ic07"), (256, b"ic08"), (512, b"ic09"),
    (1024, b"ic10"),
]:
    data = (source / f"{size}.png").read_bytes()
    parts.append(kind + struct.pack(">I", len(data) + 8) + data)
body = b"".join(parts)
target.write_bytes(b"icns" + struct.pack(">I", len(body) + 8) + body)
PY
