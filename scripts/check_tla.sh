#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE_DIR="$ROOT_DIR/.cache/tla"
JAR="$CACHE_DIR/tla2tools.jar"
TLA_VERSION="v1.8.0"
TLA_URL="https://github.com/tlaplus/tlaplus/releases/download/${TLA_VERSION}/tla2tools.jar"
TLA_SHA256="660e7b331afbf57249801377f8352d12d953c838bf94e1dedd6b4c42bc6766c8"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

mkdir -p "$CACHE_DIR"
if [[ ! -f "$JAR" ]]; then
  echo "Downloading tla2tools.jar ${TLA_VERSION} into .cache/tla/..."
  curl -fsSL -o "${JAR}.tmp" "$TLA_URL"
  ACTUAL_SHA="$(sha256_of "${JAR}.tmp")"
  if [[ "$ACTUAL_SHA" != "$TLA_SHA256" ]]; then
    rm -f "${JAR}.tmp"
    echo "ERROR: SHA-256 mismatch for tla2tools.jar (expected $TLA_SHA256, got $ACTUAL_SHA)" >&2
    exit 1
  fi
  mv "${JAR}.tmp" "$JAR"
else
  ACTUAL_SHA="$(sha256_of "$JAR")"
  if [[ "$ACTUAL_SHA" != "$TLA_SHA256" ]]; then
    echo "ERROR: cached tla2tools.jar SHA-256 mismatch (expected $TLA_SHA256, got $ACTUAL_SHA)" >&2
    exit 1
  fi
fi

if ! command -v java >/dev/null 2>&1; then
  echo "ERROR: java is required to run TLC" >&2
  exit 1
fi

run_spec() {
  local spec_name="$1"
  local spec_file="$ROOT_DIR/specs/tla/${spec_name}.tla"
  local cfg_file="$ROOT_DIR/specs/tla/${spec_name}.cfg"
  local tmp_meta
  tmp_meta="$(mktemp -d)"
  local out_file
  out_file="$(mktemp)"
  trap 'rm -rf "$tmp_meta" "$out_file"' RETURN

  echo "=== Running TLC on ${spec_name} ==="
  set +e
  java -XX:+UseParallelGC -cp "$JAR" tlc2.TLC \
    -workers "${METAFS_BUILD_JOBS:-auto}" \
    -coverage 1 \
    -cleanup \
    -noGenerateSpecTE \
    -metadir "$tmp_meta" \
    -config "$cfg_file" \
    "$spec_file" | tee "$out_file"
  local rc="${PIPESTATUS[0]}"
  set -e

  if [[ "$rc" -ne 0 ]]; then
    echo "ERROR: TLC failed on ${spec_name} with exit code ${rc}" >&2
    exit "$rc"
  fi

  if ! grep -q "Model checking completed. No error has been found." "$out_file"; then
    echo "ERROR: TLC did not report clean completion for ${spec_name}" >&2
    exit 1
  fi

  python3 - "$out_file" "$spec_name" <<'PY'
import re
import sys

path, spec_name = sys.argv[1], sys.argv[2]
text = open(path, "r", encoding="utf-8", errors="replace").read()

idx = text.rfind("The coverage statistics at ")
if idx == -1:
    print(f"ERROR: missing TLC coverage statistics for {spec_name}", file=sys.stderr)
    sys.exit(1)

section = text[idx:]
lines = section.splitlines()
action_re = re.compile(r"^<([A-Za-z0-9_]+)\s+line\s+\d+,\s*col\s+\d+\s+to\s+line\s+\d+,\s*col\s+\d+\s+of\s+module\s+([^>]+)>:\s*(\d+)(?::(\d+))?")
actions = []
for line in lines:
    m = action_re.match(line.strip())
    if m:
        name, mod, distinct = m.group(1), m.group(2), int(m.group(3))
        total = int(m.group(4)) if m.group(4) is not None else distinct
        actions.append((name, mod, distinct, total))

if not actions:
    print(f"ERROR: parsed 0 top-level actions in coverage report for {spec_name}", file=sys.stderr)
    sys.exit(1)

# TLC prints <distinct>:<total>; total == 0 means the action never fired in the reachable state graph.
zero = [a for a in actions if a[3] == 0]
revisit_only = [a for a in actions if a[3] > 0 and a[2] == 0]
print(f"Coverage summary ({spec_name}): {len(actions) - len(zero)}/{len(actions)} top-level actions fired ({len(revisit_only)} revisit-only)")
if zero:
    for name, mod, dist, total in zero:
        print(f"  UNCOVERED ACTION: {name} (module {mod}): {dist}:{total}", file=sys.stderr)
    sys.exit(1)
PY
}

if [[ "$#" -gt 0 ]]; then
  SPECS=("$@")
  for spec in "${SPECS[@]}"; do
    if [[ ! -f "$ROOT_DIR/specs/tla/${spec}.tla" || ! -f "$ROOT_DIR/specs/tla/${spec}.cfg" ]]; then
      echo "ERROR: unknown TLA+ spec '${spec}' (expected specs/tla/${spec}.tla and .cfg)" >&2
      exit 2
    fi
  done
else
  SPECS=(
    "MetaFSResourcePlane"
    "MetaFSGitSubstrate"
    "MetaFSWorkspaceTrajectory"
  )
fi

run_burst_witness_and_counterexample_checks() {
  local tmp_w
  tmp_w="$(mktemp -d)"
  trap 'rm -rf "$tmp_w"' RETURN

  cp "$ROOT_DIR/specs/tla/MetaFSResourcePlane.tla" "$tmp_w/MetaFSResourcePlane.tla"
  cp "$ROOT_DIR/specs/tla/MetaFSResourcePlane.cfg" "$tmp_w/MetaFSResourcePlane.cfg"

  local base_const
  base_const="$(sed -n '/^SPECIFICATION/,/^INVARIANTS/{ /^INVARIANTS/d; p; }' "$tmp_w/MetaFSResourcePlane.cfg")"

  echo "=== Verifying MetaFSResourcePlane Reachability Witnesses & Forbidden-Behavior Counterexample ==="
  for inv in WitnessNoIdleBurstEverFires WitnessNoOpportunisticOvercommit; do
    printf '%s\nINVARIANT %s\n' "$base_const" "$inv" > "$tmp_w/${inv}.cfg"
    set +e
    local out
    out="$(java -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers 1 -cleanup -noGenerateSpecTE -metadir "$tmp_w/m_${inv}" -config "$tmp_w/${inv}.cfg" "$tmp_w/MetaFSResourcePlane.tla" 2>&1)"
    local rc=$?
    set -e
    if [[ "$rc" -eq 0 ]] || ! grep -q "Invariant ${inv} is violated" <<<"$out"; then
      echo "ERROR: expected reachability witness violation for ${inv}, but TLC returned rc=${rc}" >&2
      echo "$out" >&2
      exit 1
    fi
    echo "  Witness confirmed: ${inv} violated as expected (reachable)."
  done

  python3 - "$tmp_w/MetaFSResourcePlane.tla" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
txt = p.read_text(encoding="utf-8")
old = "ELSE IF allowBurst /\\ used = 0 THEN MaxJobs"
new = "ELSE IF allowBurst THEN MaxJobs"
assert old in txt, "missing burst guard in MetaFSResourcePlane.tla"
p.write_text(txt.replace(old, new, 1), encoding="utf-8")
PY

  set +e
  local mut_out
  mut_out="$(java -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers 1 -cleanup -noGenerateSpecTE -metadir "$tmp_w/m_mut" -config "$tmp_w/MetaFSResourcePlane.cfg" "$tmp_w/MetaFSResourcePlane.tla" 2>&1)"
  local mut_rc=$?
  set -e
  if [[ "$mut_rc" -eq 0 ]] || ! grep -q "Invariant IdleBurstBoundedOvercommit is violated" <<<"$mut_out"; then
    echo "ERROR: mutated multi-burster spec did not violate IdleBurstBoundedOvercommit (rc=${mut_rc})" >&2
    echo "$mut_out" >&2
    exit 1
  fi
  echo "  Counterexample confirmed: removing used=0 burst guard violates IdleBurstBoundedOvercommit."
}

for spec in "${SPECS[@]}"; do
  run_spec "$spec"
  if [[ "$spec" == "MetaFSResourcePlane" ]]; then
    run_burst_witness_and_counterexample_checks
  fi
done
echo "All requested TLA+ specs (${#SPECS[@]}) passed with 0 errors, verified witnesses/counterexamples, and 100% action coverage."
