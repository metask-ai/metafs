#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
JAR="$ROOT_DIR/.cache/tla/tla2tools.jar"

if [[ ! -f "$JAR" ]]; then
  echo "ERROR: missing $JAR; run ./scripts/check_tla.sh first to download and verify tla2tools.jar" >&2
  exit 1
fi

if ! command -v java >/dev/null 2>&1; then
  echo "ERROR: java is required to run TLC" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' RETURN
TRACE_FILE="$TMP_DIR/ledger_trace.jsonl"

echo "=== Capturing real two-repo resource-plane trace via Zig E2E ==="
METAFS_LEDGER_TRACE="$TRACE_FILE" zig build test-ledger-trace --summary all

echo "=== Validating trace against MetaFSResourcePlaneTrace.tla ==="
python3 "$ROOT_DIR/scripts/check_tla_trace.py" \
  --trace "$TRACE_FILE" \
  --require-full-coverage \
  --self-test-mutations
