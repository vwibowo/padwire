#!/bin/zsh
set -euo pipefail
ROOT="${0:A:h:h}"
TMP_BINARY="$(mktemp /tmp/padwire-pair-test.XXXXXX)"
trap 'rm -f "$TMP_BINARY"' EXIT
clang -I "$ROOT/macOS/DeskWeaveMac/Sources/PadWireCrypto/include" \
    -I "$ROOT/macOS/DeskWeaveMac/Native/include" \
    "$ROOT/scripts/test-pairing-crypto.c" \
    "$ROOT/macOS/DeskWeaveMac/Sources/PadWireCrypto/PadWireCrypto.c" \
    "$ROOT/macOS/DeskWeaveMac/Native/libcrypto.a" -lc++ -o "$TMP_BINARY"
"$TMP_BINARY"
