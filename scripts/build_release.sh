#!/usr/bin/env bash
set -euo pipefail

ALLOW_DIRTY=0
CHECK_TAG=0
for arg in "$@"; do
  case "$arg" in
    --allow-dirty) ALLOW_DIRTY=1 ;;
    --check-tag) CHECK_TAG=1 ;;
    *)
      echo "usage: $0 [--allow-dirty] [--check-tag]" >&2
      exit 2
      ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(sed -nE 's/^pub const app_version: \[\]const u8 = "([^"]+)";/\1/p' "$REPO_ROOT/src/core/root.zig")"
if [[ -z "$VERSION" ]]; then
  echo "error: failed to parse app_version from src/core/root.zig" >&2
  exit 1
fi

if [[ "$ALLOW_DIRTY" -eq 0 ]]; then
  if [[ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]]; then
    echo "error: working tree is dirty (commit changes or pass --allow-dirty)" >&2
    exit 1
  fi
fi

if [[ "$CHECK_TAG" -eq 1 ]]; then
  HEAD_TAG="$(git -C "$REPO_ROOT" describe --exact-match --tags HEAD 2>/dev/null || true)"
  if [[ "$HEAD_TAG" != "v${VERSION}" ]]; then
    echo "error: HEAD tag '${HEAD_TAG:-<none>}' does not match expected 'v${VERSION}'" >&2
    exit 1
  fi
fi

GIT_COMMIT="$(git -C "$REPO_ROOT" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
DIST_DIR="$REPO_ROOT/dist"
TARGETS=(
  "aarch64-macos"
  "x86_64-linux-musl"
  "aarch64-linux-musl"
)

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

if [[ ! -f "$REPO_ROOT/plugins/metafs/dist/studio.html" ]]; then
  echo "error: missing plugins/metafs/dist/studio.html (rebuild from plugins/metafs/studio-ui first)" >&2
  exit 1
fi

# Verify version sync across Zig, all plugin manifests, MCP server, and Studio UI.
ZON_VER="$(sed -nE 's/^[[:space:]]*\.version = "([^"]+)",/\1/p' "$REPO_ROOT/build.zig.zon")"
PLUGIN_VER="$(sed -nE 's/^[[:space:]]*"version": "([^"]+)",/\1/p' "$REPO_ROOT/plugins/metafs/plugin.json" | head -n1)"
CLAUDE_PLUGIN_VER="$(sed -nE 's/^[[:space:]]*"version": "([^"]+)",/\1/p' "$REPO_ROOT/plugins/metafs/.claude-plugin/plugin.json" | head -n1)"
CLAUDE_MP_VER="$(sed -nE 's/^[[:space:]]*"version": "([^"]+)",/\1/p' "$REPO_ROOT/.claude-plugin/marketplace.json" | head -n1)"
CODEX_PLUGIN_VER="$(sed -nE 's/^[[:space:]]*"version": "([^"]+)",/\1/p' "$REPO_ROOT/plugins/metafs/.codex-plugin/plugin.json" | head -n1)"
MCP_VER="$(sed -nE 's/^[[:space:]]*version: "([^"]+)",/\1/p' "$REPO_ROOT/plugins/metafs/scripts/mcp-server.mjs" | head -n1)"
UI_VER="$(sed -nE 's/^[[:space:]]*"version": "([^"]+)",/\1/p' "$REPO_ROOT/plugins/metafs/studio-ui/package.json" | head -n1)"
for pair in \
  "build.zig.zon:$ZON_VER" \
  "plugins/metafs/plugin.json:$PLUGIN_VER" \
  "plugins/metafs/.claude-plugin/plugin.json:$CLAUDE_PLUGIN_VER" \
  ".claude-plugin/marketplace.json:$CLAUDE_MP_VER" \
  "plugins/metafs/.codex-plugin/plugin.json:$CODEX_PLUGIN_VER" \
  "plugins/metafs/scripts/mcp-server.mjs:$MCP_VER" \
  "plugins/metafs/studio-ui/package.json:$UI_VER"; do
  file="${pair%%:*}"
  got="${pair#*:}"
  if [[ "$got" != "$VERSION" ]]; then
    echo "error: version mismatch in $file (expected '$VERSION', got '${got:-<empty>}')" >&2
    exit 1
  fi
done

# Verify single-source parity between standalone skills/metafs/SKILL.md and plugin metafs-workspace/SKILL.md.
diff -u \
  <(sed '2s/^name: metafs$/name: metafs-workspace/' "$REPO_ROOT/skills/metafs/SKILL.md") \
  "$REPO_ROOT/plugins/metafs/skills/metafs-workspace/SKILL.md" >/dev/null || {
  echo "error: plugins/metafs/skills/metafs-workspace/SKILL.md drifted from skills/metafs/SKILL.md" >&2
  exit 1
}

for target in "${TARGETS[@]}"; do
  stage_dir="$DIST_DIR/stage-$target"
  prefix_dir="$DIST_DIR/prefix-$target"
  pkg_name="metafs-${VERSION}-${target}"
  tar_path="$DIST_DIR/${pkg_name}.tar.gz"

  mkdir -p "$stage_dir/$pkg_name/docs" "$stage_dir/$pkg_name/skills/metafs" "$stage_dir/$pkg_name/plugins/metafs"
  zig build -Dtarget="$target" -Doptimize=ReleaseSafe -Dgit-commit="$GIT_COMMIT" -p "$prefix_dir" --prefix-exe-dir bin

  cp "$prefix_dir/bin/metafs" "$stage_dir/$pkg_name/metafs"
  chmod 0755 "$stage_dir/$pkg_name/metafs"
  cp "$REPO_ROOT/LICENSE" "$stage_dir/$pkg_name/LICENSE"
  cp "$REPO_ROOT/THIRD_PARTY_NOTICES.md" "$stage_dir/$pkg_name/THIRD_PARTY_NOTICES.md"
  cp "$REPO_ROOT/README.md" "$stage_dir/$pkg_name/README.md"
  cp "$REPO_ROOT/README.zh-CN.md" "$stage_dir/$pkg_name/README.zh-CN.md"
  cp "$REPO_ROOT/CHANGELOG.md" "$stage_dir/$pkg_name/CHANGELOG.md"
  cp "$REPO_ROOT/DESIGN.md" "$stage_dir/$pkg_name/DESIGN.md"
  cp "$REPO_ROOT/docs/JSON_SCHEMA_V1.md" "$stage_dir/$pkg_name/docs/JSON_SCHEMA_V1.md"
  cp "$REPO_ROOT/docs/JSON_SCHEMA_V2.md" "$stage_dir/$pkg_name/docs/JSON_SCHEMA_V2.md"
  cp "$REPO_ROOT/docs/RFC_V2_DOMAIN_MODEL.md" "$stage_dir/$pkg_name/docs/RFC_V2_DOMAIN_MODEL.md"
  cp "$REPO_ROOT/docs/RFC_LOCAL_STORAGE_AND_SLOTS.md" "$stage_dir/$pkg_name/docs/RFC_LOCAL_STORAGE_AND_SLOTS.md"
  cp "$REPO_ROOT/skills/metafs/SKILL.md" "$stage_dir/$pkg_name/skills/metafs/SKILL.md"
  cp -R "$REPO_ROOT/.claude-plugin" "$stage_dir/$pkg_name/.claude-plugin"
  cp -R "$REPO_ROOT/.agents" "$stage_dir/$pkg_name/.agents"
  for entry in "$REPO_ROOT/plugins/metafs"/* "$REPO_ROOT/plugins/metafs"/.*; do
    base="$(basename "$entry")"
    case "$base" in
      .|..|studio-ui) continue ;;
    esac
    [[ -e "$entry" ]] || continue
    cp -R "$entry" "$stage_dir/$pkg_name/plugins/metafs/$base"
  done
  rm -f "$stage_dir/$pkg_name/plugins/metafs/scripts/test_plugin.mjs"

  COPYFILE_DISABLE=1 tar -C "$stage_dir" -czf "$tar_path" "$pkg_name"
  rm -rf "$stage_dir" "$prefix_dir"
done

(
  cd "$DIST_DIR"
  printf '%s\n' "${VERSION}" > VERSION
  shasum -a 256 metafs-"${VERSION}"-*.tar.gz > SHA256SUMS.txt
  shasum -a 256 -c SHA256SUMS.txt
)
