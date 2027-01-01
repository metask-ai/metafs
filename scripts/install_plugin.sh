#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLUGIN_SRC="$ROOT_DIR/plugins/metafs"
SKILL_SRC="$ROOT_DIR/skills/metafs/SKILL.md"
PLUGIN_DST="${METAFS_PLUGIN_DIR:-$HOME/.gemini/config/plugins/metafs}"
SKILL_DST_DIR="${METAFS_SKILL_DIR:-$HOME/.agents/skills/metafs}"
BIN_DIR="${METAFS_BIN_DIR:-$HOME/.local/bin}"
SKIP_BUILD=0

TMP_BIN=""
STAGE_DIR=""
TMP_SKILL=""
cleanup() {
  if [[ -n "$TMP_BIN" && -e "$TMP_BIN" ]]; then rm -f "$TMP_BIN"; fi
  if [[ -n "$STAGE_DIR" && -e "$STAGE_DIR" ]]; then rm -rf "$STAGE_DIR"; fi
  if [[ -n "$TMP_SKILL" && -e "$TMP_SKILL" ]]; then rm -f "$TMP_SKILL"; fi
}
trap cleanup EXIT

for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    -h|--help)
      echo "Usage: $0 [--skip-build]"
      echo "Builds native ReleaseSafe metafs -> ~/.local/bin/metafs, installs plugins/metafs -> ~/.gemini/config/plugins/metafs,"
      echo "and syncs skills/metafs/SKILL.md -> ~/.agents/skills/metafs/SKILL.md (when ~/.agents exists or METAFS_SKILL_DIR is set)."
      echo "Env overrides: METAFS_BIN_DIR, METAFS_PLUGIN_DIR, METAFS_SKILL_DIR"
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
  <(sed '2s/^name: metafs$/name: metafs-workspace/' "$SKILL_SRC") \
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
  TMP_BIN=""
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
  exit 1
fi
rm -rf "$PLUGIN_DST"
mv "$STAGE_DIR" "$PLUGIN_DST"
STAGE_DIR=""
echo "Installed plugin: $PLUGIN_DST"

if [[ -n "${METAFS_SKILL_DIR:-}" || -d "$HOME/.agents" ]]; then
  mkdir -p "$SKILL_DST_DIR"
  TMP_SKILL="$SKILL_DST_DIR/.SKILL.md.tmp.$$"
  install -m 0644 "$SKILL_SRC" "$TMP_SKILL"
  mv -f "$TMP_SKILL" "$SKILL_DST_DIR/SKILL.md"
  TMP_SKILL=""
  echo "Installed standalone skill: $SKILL_DST_DIR/SKILL.md"
fi
