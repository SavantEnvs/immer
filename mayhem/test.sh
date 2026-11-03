#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# Each build-tests/test/<name> is a Catch2 executable. Running it must print Catch2's own summary
# ("All tests passed (N assertions in M test cases)", or "test cases: M | M passed" when a case has no
# assertions); an executable that exits 0 without printing one (a neutered program) counts as a failure.
TEST_DIR="$SRC/build-tests/test"
[ -d "$TEST_DIR" ] || { echo "missing $TEST_DIR — mayhem/build.sh did not build the tests" >&2; emit_ctrf "catch2" 0 1 0; exit 1; }

passed=0; failed=0; skipped=0
for exe in "$TEST_DIR"/*; do
  [ -f "$exe" ] && [ -x "$exe" ] || continue
  # upstream ships a few `int main() { return 0; }` stubs with no Catch2 code at all; nothing to assert.
  if ! grep -qa Catch "$exe"; then skipped=$(( skipped + 1 )); continue; fi
  out="$("$exe" 2>&1)"; rc=$?
  cases="$(sed -nE 's/^All tests passed \([0-9]+ assertions? in ([0-9]+) test cases?\)$/\1/p; s/^test cases: ([0-9]+) \| \1 passed$/\1/p' <<<"$out" | head -n1)"
  if [ $rc -eq 0 ] && [ -n "$cases" ]; then
    passed=$(( passed + cases ))
  else
    failed=$(( failed + 1 ))
    echo "FAILED: $exe (exit $rc)" >&2
    tail -n 20 <<<"$out" >&2
  fi
done
[ $(( passed + failed )) -gt 0 ] || { echo "no test executables found in $TEST_DIR" >&2; failed=1; }

emit_ctrf "catch2" "$passed" "$failed" "$skipped"
