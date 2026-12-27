#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLUGIN_SRC="$ROOT_DIR/plugins/metafs"
PLUGIN_DST="${METAFS_PLUGIN_DIR:-$HOME/.gemini/config/plugins/metafs}"
BIN_DIR="${METAFS_BIN_DIR:-$HOME/.local/bin}"
SKIP_BUILD=0

for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    -h|--help)
      echo "Usage: $0 [--skip-build]"
      echo "Builds native ReleaseSafe metafs -> ~/.local/bin/metafs and installs plugins/metafs -> ~/.gemini/config/plugins/metafs"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

# Verify single-source parity between standalone skills/metafs/SKILL.md and plugin metafs-workspace/SKILL.md.
diff -u \
  <(sed '2s/^name: metafs$/name: metafs-workspace/' "$ROOT_DIR/skills/metafs/SKILL.md") \
  "$PLUGIN_SRC/skills/metafs-workspace/SKILL.md" >/dev/null || {
  echo "ERROR: plugins/metafs/skills/metafs-workspace/SKILL.md drifted from skills/metafs/SKILL.md" >&2
  exit 1
}

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  echo "Building native ReleaseSafe metafs..."
  (cd "$ROOT_DIR" && zig build -Doptimize=ReleaseSafe)
  mkdir -p "$BIN_DIR"
  TMP_BIN="$BIN_DIR/.metafs.tmp.$$"
  install -m 0755 "$ROOT_DIR/zig-out/bin/metafs" "$TMP_BIN"
  mv -f "$TMP_BIN" "$BIN_DIR/metafs"
  echo "Installed binary: $BIN_DIR/metafs ($("$BIN_DIR/metafs" --version))"
fi

mkdir -p "$(dirname "$PLUGIN_DST")"
STAGE_DIR="$(dirname "$PLUGIN_DST")/.metafs.stage.$$"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"
for entry in "$PLUGIN_SRC"/* "$PLUGIN_SRC"/.*; do
  base="$(basename "$entry")"
  case "$base" in
    .|..|studio-ui) continue ;;
  esac
  [[ -e "$entry" ]] || continue
  cp -R "$entry" "$STAGE_DIR/$base"
done
rm -f "$STAGE_DIR/scripts/test_plugin.mjs"
if [[ ! -f "$STAGE_DIR/dist/studio.html" ]]; then
  echo "ERROR: missing plugins/metafs/dist/studio.html (rebuild from plugins/metafs/studio-ui first)" >&2
  rm -rf "$STAGE_DIR"
  exit 1
fi
rm -rf "$PLUGIN_DST"
mv "$STAGE_DIR" "$PLUGIN_DST"

echo "Installed plugin: $PLUGIN_DST"
