#!/usr/bin/env bash
set -Eeuo pipefail
SOURCE_DIR="$(cd "${1:?source directory is required}" && pwd)"
MODE="${2:-all}"
BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -d "$SOURCE_DIR/web/default/src" ]]; then
  FRONTEND="$SOURCE_DIR/web/default"
else
  FRONTEND="$SOURCE_DIR/web"
fi
case "$MODE" in
  go|frontend|all) ;;
  *) printf 'unknown verification mode: %s\n' "$MODE" >&2; exit 1 ;;
esac
if [[ "$MODE" != frontend ]]; then
  cd "$SOURCE_DIR"
  GOWORK=off go -C relaykit build ./...
  # The image build compiles main after creating the real embedded frontend.
  GOWORK=off go build ./controller ./router ./relay/... ./model ./service/... ./pkg/drain
fi
if [[ "$MODE" == frontend || "$MODE" == all ]]; then
  cd "$SOURCE_DIR/web"
  bun install --frozen-lockfile
  cd "$FRONTEND"
  bun run typecheck
  # Check the reviewed patch surface; upstream files touched by small hunks may
  # carry pre-existing lint debt introduced by upstream linter upgrades.
  python3 - "$BUNDLE_DIR" "$SOURCE_DIR" "$FRONTEND" <<'PYLINT'
import collections
import json
import subprocess
import sys
from pathlib import Path

bundle_dir = Path(sys.argv[1])
source_dir = Path(sys.argv[2])
frontend_dir = Path(sys.argv[3])
frontend_rel = frontend_dir.relative_to(source_dir).as_posix()

new_files = set()
modified_files = set()
for patch in sorted((bundle_dir / "patches").glob("*.patch")):
    prev_header = ""
    for line in patch.read_text(encoding="utf-8").splitlines():
        if line.startswith("--- "):
            prev_header = line
        elif line.startswith("+++ b/web/src/"):
            rel = line.removeprefix("+++ b/web/")
            if rel.endswith((".ts", ".tsx")):
                if prev_header == "--- /dev/null":
                    new_files.add(rel)
                else:
                    modified_files.add(rel)

modified_files -= new_files
changed_ts = sorted(new_files | modified_files)
if not changed_ts:
    sys.exit(0)

def run_oxlint(files):
    proc = subprocess.run(
        ["bun", "x", "oxlint", "-c", ".oxlintrc.json", "--format", "json", *files],
        cwd=frontend_dir,
        capture_output=True,
        text=True,
        check=False,
    )
    if not proc.stdout.strip():
        sys.stderr.write(proc.stderr)
        raise SystemExit(proc.returncode or 1)
    data = json.loads(proc.stdout)
    return [d for d in data.get("diagnostics", []) if d.get("severity") == "error"]

def norm_file(name):
    p = Path(name)
    if p.is_absolute():
        try:
            return p.relative_to(frontend_dir).as_posix()
        except ValueError:
            return p.as_posix()
    return p.as_posix().removeprefix("./")

def diag_key(d):
    return (norm_file(d.get("filename", "")), d.get("code", ""), d.get("message", ""))

def format_diag(d):
    loc = ""
    labels = d.get("labels") or []
    if labels and isinstance(labels[0], dict):
        span = labels[0].get("span") or {}
        if span.get("line"):
            loc = f":{span['line']}:{span.get('column', 1)}"
    return f"{norm_file(d.get('filename', ''))}{loc} [{d.get('code', '')}]: {d.get('message', '')}"

patched_errors = run_oxlint(changed_ts)
if not patched_errors:
    print(f"[verify-release] oxlint passed on {len(changed_ts)} patch-touched files")
    sys.exit(0)

upstream_commit = ""
meta = source_dir / ".linjzy/BUILD-METADATA"
if meta.is_file():
    for line in meta.read_text(encoding="utf-8").splitlines():
        if line.startswith("upstream_commit="):
            upstream_commit = line.split("=", 1)[1].strip()
            break

# Compare only modified upstream files that reported errors against upstream baseline.
errored_modified = sorted(
    f for f in modified_files
    if any(norm_file(d.get("filename", "")) == f for d in patched_errors)
)
baseline_counts = collections.Counter()
if errored_modified and upstream_commit:
    originals = {}
    try:
        for rel in errored_modified:
            full = frontend_dir / rel
            git_path = f"{frontend_rel}/{rel}"
            up = subprocess.run(
                ["git", "show", f"{upstream_commit}:{git_path}"],
                cwd=source_dir,
                capture_output=True,
                check=False,
            )
            if up.returncode == 0:
                originals[full] = full.read_bytes()
                full.write_bytes(up.stdout)
        if originals:
            base_targets = sorted(p.relative_to(frontend_dir).as_posix() for p in originals)
            for d in run_oxlint(base_targets):
                baseline_counts[diag_key(d)] += 1
    finally:
        for full, content in originals.items():
            full.write_bytes(content)

remaining = []
ignored = 0
for d in patched_errors:
    key = diag_key(d)
    if norm_file(d.get("filename", "")) in modified_files and baseline_counts[key] > 0:
        baseline_counts[key] -= 1
        ignored += 1
        print(f"[verify-release] ignoring pre-existing upstream oxlint error: {format_diag(d)}")
    else:
        remaining.append(d)

if remaining:
    for d in remaining:
        sys.stderr.write(f"ERROR: {format_diag(d)}\n")
    raise SystemExit(1)
print(f"[verify-release] oxlint passed ({ignored} pre-existing upstream errors ignored)")
PYLINT
  if [[ "${BUILD_FRONTEND:-true}" == true ]]; then bun run build; fi
fi
