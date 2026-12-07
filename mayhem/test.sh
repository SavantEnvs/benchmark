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

# 1) Upstream's own suite (test/CMakeLists.txt: the output_test-based reporter golden checks, the
#    filter/min_time/repetitions/spec_arg flag tests, and the 16 add_gtest googletest unit tests such
#    as commandlineflags_gtest, min_time_parse_gtest, string_util_gtest), built by build.sh.
T="$SRC/build-tests"
[ -f "$T/CTestTestfile.cmake" ] || { echo "build-tests missing — run mayhem/build.sh first" >&2; exit 1; }
[ -x "$T/test/commandlineflags_gtest" ] || { echo "googletest tests missing from build-tests — build.sh bug" >&2; exit 1; }
log=$(mktemp)
# locale_impermeability_test needs the en_US.UTF-8 locale, which the base image does not generate;
# it is excluded and reported as skipped.
SKIP_RE='^locale_impermeability_test$'
skipped=1
(cd "$T" && ctest -j"$MAYHEM_JOBS" --output-on-failure -E "$SKIP_RE") >"$log" 2>&1
cat "$log"
line=$(grep -E '[0-9]+% tests passed, [0-9]+ tests? failed out of [0-9]+' "$log" | tail -1)
# (100% passed prints "0 tests failed out of N")
if [ -z "$line" ]; then
  echo "could not parse ctest summary" >&2
  emit_ctrf "cmake-ctest" 0 1 "$skipped"
  exit 1
fi
failed=$(echo "$line" | sed -E 's/.* ([0-9]+) tests? failed out of ([0-9]+).*/\1/')
total=$(echo "$line" | sed -E 's/.* ([0-9]+) tests? failed out of ([0-9]+).*/\2/')
passed=$(( total - failed ))

# 2) Known-answer checks on the CLI + reporters (golden values asserted from the shell, so a
#    neutered binary that prints nothing fails them).
check() {  # check <desc> <expected-regex> <cmd...>
  local desc="$1" re="$2"; shift 2
  local out
  out=$("$@" 2>&1)
  if printf '%s\n' "$out" | grep -Eq -- "$re"; then
    echo "PASS: $desc"; passed=$((passed + 1))
  else
    echo "FAIL: $desc — expected /$re/ in:"; printf '%s\n' "$out" | head -20; failed=$((failed + 1))
  fi
}
B="$T/test"
check "filter lists exactly the chosen benchmark" '^BM_empty$' \
  "$B/basic_test" --benchmark_list_tests --benchmark_filter='^BM_empty$'
check "negative filter drops BM_empty" '^BM_spin_empty/8$' \
  "$B/basic_test" --benchmark_list_tests --benchmark_filter='-BM_empty'
check "JSON reporter: name + explicit iteration count" '"iterations": 7,' \
  "$B/basic_test" --benchmark_filter='^BM_empty$' --benchmark_min_time=7x --benchmark_format=json
check "JSON reporter: custom context k=v" '"kfuzz": "vfuzz"' \
  "$B/basic_test" --benchmark_filter='^BM_empty$' --benchmark_min_time=1x --benchmark_format=json --benchmark_context=kfuzz=vfuzz
check "CSV reporter header" '^name,iterations,real_time,cpu_time,time_unit' \
  "$B/basic_test" --benchmark_filter='^BM_empty$' --benchmark_min_time=1x --benchmark_format=csv
check "repetitions produce a mean aggregate" '^BM_empty_mean ' \
  "$B/basic_test" --benchmark_filter='^BM_empty$' --benchmark_min_time=1x --benchmark_repetitions=3 --benchmark_color=false
check "invalid time unit is rejected with usage" 'benchmark \[--benchmark_list_tests' \
  "$B/basic_test" --benchmark_time_unit=zz

emit_ctrf "cmake-ctest" "$passed" "$failed" "$skipped"
