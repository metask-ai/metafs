#!/usr/bin/env bash
set -euo pipefail

VERSION="0.1.0"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$REPO_ROOT/dist"
TARGETS=(
  "aarch64-macos"
  "x86_64-linux-musl"
  "aarch64-linux-musl"
)

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

for target in "${TARGETS[@]}"; do
  stage_dir="$DIST_DIR/stage-$target"
  prefix_dir="$DIST_DIR/prefix-$target"
  pkg_name="metafs-${VERSION}-${target}"
  tar_path="$DIST_DIR/${pkg_name}.tar.gz"

  mkdir -p "$stage_dir/$pkg_name/docs"
  zig build -Dtarget="$target" -Doptimize=ReleaseSafe -p "$prefix_dir" --prefix-exe-dir bin

  cp "$prefix_dir/bin/metafs" "$stage_dir/$pkg_name/metafs"
  chmod 0755 "$stage_dir/$pkg_name/metafs"
  cp "$REPO_ROOT/DESIGN.md" "$stage_dir/$pkg_name/DESIGN.md"
  cp "$REPO_ROOT/docs/JSON_SCHEMA_V1.md" "$stage_dir/$pkg_name/docs/JSON_SCHEMA_V1.md"

  tar -C "$stage_dir" -czf "$tar_path" "$pkg_name"
  rm -rf "$stage_dir" "$prefix_dir"
done

(
  cd "$DIST_DIR"
  shasum -a 256 metafs-"${VERSION}"-*.tar.gz > SHA256SUMS.txt
  shasum -a 256 -c SHA256SUMS.txt
)
