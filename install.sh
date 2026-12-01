#!/usr/bin/env bash
# Link fc-scopes into mpv's script directory. One file, any mpv.
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)/fc-scopes.lua"
DEST_DIR="${MPV_SCRIPTS:-${XDG_CONFIG_HOME:-$HOME/.config}/mpv/scripts}"
mkdir -p "$DEST_DIR"
ln -sfn "$SRC" "$DEST_DIR/fc-scopes.lua"
echo "mpv script: $DEST_DIR/fc-scopes.lua -> $SRC"
echo "reload mpv. keys: c toggle · 1 10s · 2 30s · 3 60s"
echo "chunks: ~/Movies/fc-watch-chunks/"
