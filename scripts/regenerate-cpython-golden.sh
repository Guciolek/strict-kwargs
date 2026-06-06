#!/usr/bin/env bash
#
# Regenerate the differential completeness golden baseline (issue #192):
# tests/data/cpython_completeness_golden.tsv.
#
# Usage:
#   scripts/regenerate-cpython-golden.sh            # use the pinned ref below
#   scripts/regenerate-cpython-golden.sh <git-ref>  # pin to a different ref
#
# The baseline is the set of `(path, line, column, callee)` diagnostics the
# checker MUST keep reporting for the pinned CPython checkout. The completeness
# test (`tests/cpython_completeness.rs`) asserts the full-tree scan is a
# SUPERSET of it, catching a regression that silently drops real, ty-resolvable
# violations (the issue #191 single-session failure mode).
#
# Because ty resolution is non-deterministic run-to-run, this script:
#   1. clones the pinned CPython ref,
#   2. scans the whole tree several times,
#   3. keeps only diagnostics present in EVERY run (the conservative
#      intersection), and
#   4. restricts the result to stable real-library packages,
# so the per-OS baseline never contains a jitter-prone entry.
#
# IMPORTANT: ty resolution also differs by OS — a few entries resolve on macOS
# but not Linux, and vice versa. The CI gate runs on Linux, so the committed
# baseline must hold there; to also keep a local `cargo test` green on macOS,
# the committed file is the INTERSECTION of a Linux run and a macOS run of this
# script. Regenerate on each OS, then commit only entries present in both. On a
# macOS workstation the Linux run is easiest in a container, e.g.:
#
#   docker run --rm -v "$PWD":/repo -e CARGO_TARGET_DIR=/tmp/t -w /tmp \
#     rust:bookworm bash -c 'apt-get update -qq && \
#       apt-get install -y -qq python3 git curl ca-certificates && \
#       curl -LsSf https://astral.sh/uv/install.sh | sh && \
#       export PATH="$HOME/.local/bin:$PATH" && uv tool install ty==0.0.42 && \
#       export PATH="$(uv tool dir --bin):$PATH" && \
#       cargo build --manifest-path /repo/Cargo.toml --release --bin strict-kwargs && \
#       ...scan /repo via the pinned ref...'
#
# (cargo is pointed at the manifest so a conductor git-worktree checkout, whose
# .git pointer is outside the mount, does not trip git-based tooling.)
#
# Requires `ty` on PATH (the resolver backend) and python3.

set -euo pipefail

# Keep this ref in sync with `CPYTHON_REF` in .github/workflows/ci.yml and
# .github/workflows/full-dry-runs.yml so every CPython-backed job pins the same
# tree.
REF="${1:-8b31d08e62b9714cf8dd1d8b19afa5ecbad2414a}"
REPO="https://github.com/python/cpython.git"

# Stable real-library packages the baseline is drawn from. Lib/test is
# deliberately excluded: it holds the bulk of the violations and nearly all of
# ty's run-to-run jitter, so it is poor golden material.
PACKAGES="Lib/asyncio/ Lib/email/ Lib/http/ Lib/importlib/ Lib/multiprocessing/ Lib/unittest/"

# Number of full-tree scans to intersect. More runs => more conservative.
RUNS="${STRICT_KWARGS_GOLDEN_RUNS:-4}"

# The baseline depends on ty's resolution output, so it is tied to a specific
# ty version. Regenerate with exactly this version, and keep it in sync with
# `TY_VERSION` in .github/workflows/ci.yml so the gate uses the same ty the
# baseline was captured with. Bumping ty means regenerating the baseline.
TY_VERSION="0.0.42"

ROOT="$(git rev-parse --show-toplevel)"
GOLDEN="${ROOT}/tests/data/cpython_completeness_golden.tsv"

if ! command -v ty >/dev/null 2>&1; then
  echo "error: ty must be on PATH (the resolver backend)" >&2
  exit 1
fi

INSTALLED_TY="$(ty version | awk '{print $2}')"
if [ "${INSTALLED_TY}" != "${TY_VERSION}" ]; then
  echo "error: ty ${TY_VERSION} is required to regenerate the baseline, but" \
    "ty ${INSTALLED_TY} is on PATH. Install it with:" >&2
  echo "  uv tool install ty==${TY_VERSION}" >&2
  echo "(or bump TY_VERSION here and in ci.yml if you intend to move ty)." >&2
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/cpython-golden.XXXXXX")"
cleanup() { rm -rf "${WORK}"; }
trap cleanup EXIT

CHECKOUT="${WORK}/cpython"
echo "==> Cloning CPython @ ${REF}"
mkdir -p "${CHECKOUT}"
git -C "${CHECKOUT}" init --quiet
git -C "${CHECKOUT}" remote add origin "${REPO}"
git -C "${CHECKOUT}" fetch --depth=1 --quiet origin "${REF}"
git -C "${CHECKOUT}" checkout --detach --quiet FETCH_HEAD
RESOLVED="$(git -C "${CHECKOUT}" rev-parse HEAD)"

echo "==> Building strict-kwargs (release)"
( cd "${ROOT}" && cargo build --release --locked --bin strict-kwargs )
TARGET_DIR="${CARGO_TARGET_DIR:-${ROOT}/target}"
BIN="${TARGET_DIR}/release/strict-kwargs"

for run in $(seq 1 "${RUNS}"); do
  echo "==> Scan ${run}/${RUNS}"
  # `check` exits non-zero when it finds violations; that is expected here.
  "${BIN}" check --output-format json "${CHECKOUT}" \
    > "${WORK}/run${run}.json" 2>/dev/null || true
done

echo "==> Intersecting runs and restricting to stable packages"
CHECKOUT="${CHECKOUT}" GOLDEN="${GOLDEN}" REF="${RESOLVED}" \
  PACKAGES="${PACKAGES}" RUNS="${RUNS}" WORK="${WORK}" \
  TY_VERSION="${TY_VERSION}" python3 - <<'PY'
import json
import os

work = os.environ["WORK"]
checkout = os.environ["CHECKOUT"].rstrip("/") + "/"
packages = tuple(os.environ["PACKAGES"].split())
runs = int(os.environ["RUNS"])
ref = os.environ["REF"]
ty_version = os.environ["TY_VERSION"]
golden = os.environ["GOLDEN"]


def load(n):
    with open(f"{work}/run{n}.json") as handle:
        data = json.load(handle)
    entries = set()
    for item in data:
        rel = item["filename"].replace(checkout, "")
        entries.add(
            (rel, item["location"]["row"], item["location"]["column"], item["callee"])
        )
    return entries


intersection = set.intersection(*(load(n) for n in range(1, runs + 1)))
subset = sorted(
    entry for entry in intersection if entry[0].startswith(packages)
)

# A tab separates fields, so a tab or newline in a callee would corrupt the
# format; fail loudly rather than write a corrupt baseline.
for _, _, _, callee in subset:
    if "\t" in callee or "\n" in callee:
        raise SystemExit(f"callee contains a tab/newline, cannot serialize: {callee!r}")

header = [
    "# Differential completeness golden baseline for issue #192.",
    "#",
    "# Each non-comment line is a tab-separated diagnostic that strict-kwargs",
    "# MUST keep reporting for the pinned CPython checkout:",
    "#     <relative-path>\\t<line>\\t<column>\\t<callee>",
    "#",
    "# The full-tree scan is asserted to be a SUPERSET of these entries (it may",
    "# find more, never fewer) so a regression that silently drops real,",
    "# ty-resolvable violations -- the issue #191 single-session failure mode --",
    "# fails the build. Entries are the intersection of several full-tree runs,",
    "# restricted to stable real-library packages, so ty's run-to-run jitter does",
    "# not make the superset check flaky.",
    "#",
    "# This file is a SINGLE-OS baseline. ty resolution differs by OS, so the",
    "# committed baseline is the intersection of this file with one regenerated",
    "# on the other OS (see the script header). The entries also depend on ty's",
    "# version, so the baseline is tied to the ty version below; the CI gate",
    "# pins the same version. Bumping ty requires bumping TY_VERSION in ci.yml",
    "# and this script and regenerating.",
    "#",
    f"# Pinned CPython ref: {ref}",
    f"# Generated with ty: {ty_version}",
    "# Regenerate with: scripts/regenerate-cpython-golden.sh",
]
with open(golden, "w") as handle:
    handle.write("\n".join(header) + "\n")
    for rel, row, col, callee in subset:
        handle.write(f"{rel}\t{row}\t{col}\t{callee}\n")

print(f"==> Wrote {len(subset)} entries to {golden}")
PY

echo
echo "Done. Baseline regenerated for CPython @ ${RESOLVED}."
echo "Review the diff:  git -C \"${ROOT}\" diff -- tests/data/cpython_completeness_golden.tsv"
