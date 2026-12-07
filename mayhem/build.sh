#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# Upstream's CMake options shared by every build: no libpfm (perf_event_open is not available in
# fuzzing containers), no -Werror (clang-19 warnings are not this integration's business), no install
# rules, never download. googletest is never bundled/downloaded: the test build below finds the
# image's apt googletest/googlemock (mayhem/Dockerfile) with find_package(GTest CONFIG).
COMMON_CMAKE=(-G Ninja -DBENCHMARK_ENABLE_WERROR=OFF -DBENCHMARK_ENABLE_LIBPFM=OFF
              -DBENCHMARK_ENABLE_INSTALL=OFF -DBENCHMARK_USE_BUNDLED_GTEST=OFF
              -DBENCHMARK_DOWNLOAD_DEPENDENCIES=OFF -DBUILD_SHARED_LIBS=OFF)
# Fuzz builds: Debug build type keeps assert()s (no -DNDEBUG); its default -g (DWARF-5) is replaced
# so $DEBUG_FLAGS' -gdwarf-3 is the only debug flag.
FUZZ_CMAKE=(-DCMAKE_BUILD_TYPE=Debug -DCMAKE_CXX_FLAGS_DEBUG=-O1 -DCMAKE_C_FLAGS_DEBUG=-O1
            -DBENCHMARK_ENABLE_TESTING=OFF -DBENCHMARK_ENABLE_GTEST_TESTS=OFF)
HARNESS_FLAGS=(-std=c++17 -O1 -DBENCHMARK_STATIC_DEFINE -I"$SRC/include")

mkdir -p "$SRC/build-fuzz"
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$SRC/build-fuzz/lsan_off.o"

# 1) libbenchmark instrumented for libFuzzer (+ ASan/UBSan) -> reporter_fuzz
cmake -S "$SRC" -B "$SRC/build-fuzz" "${COMMON_CMAKE[@]}" "${FUZZ_CMAKE[@]}" \
  -DCMAKE_C_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -fsanitize=fuzzer-no-link" \
  -DCMAKE_CXX_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -fsanitize=fuzzer-no-link"
cmake --build "$SRC/build-fuzz" -j"$MAYHEM_JOBS" --target benchmark

$CXX $SANITIZER_FLAGS $DEBUG_FLAGS "${HARNESS_FLAGS[@]}" $LIB_FUZZING_ENGINE \
  "$SRC/mayhem/harnesses/reporter_fuzz.cc" "$SRC/build-fuzz/lsan_off.o" \
  "$SRC/build-fuzz/src/libbenchmark.a" -lpthread -o "$SRC/reporter_fuzz"
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$SRC/build-fuzz/standalone_main.o"
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS "${HARNESS_FLAGS[@]}" \
  "$SRC/mayhem/harnesses/reporter_fuzz.cc" "$SRC/build-fuzz/standalone_main.o" "$SRC/build-fuzz/lsan_off.o" \
  "$SRC/build-fuzz/src/libbenchmark.a" -lpthread -lm -o "$SRC/reporter_fuzz-standalone"

# 2) libbenchmark instrumented for AFL (+ ASan/UBSan) -> cli_fuzz, a file-input target: Initialize()
#    exit()s on invalid flag values, so it runs one input per process. An AFL binary is its own
#    reproducer, so there is no -standalone.
CC=afl-clang-fast CXX=afl-clang-fast++ cmake -S "$SRC" -B "$SRC/build-afl" "${COMMON_CMAKE[@]}" "${FUZZ_CMAKE[@]}" \
  -DCMAKE_C_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS" \
  -DCMAKE_CXX_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS"
AFL_QUIET=1 cmake --build "$SRC/build-afl" -j"$MAYHEM_JOBS" --target benchmark
AFL_QUIET=1 afl-clang-fast++ $SANITIZER_FLAGS $DEBUG_FLAGS "${HARNESS_FLAGS[@]}" \
  "$SRC/mayhem/harnesses/cli_fuzz.cc" "$SRC/build-fuzz/lsan_off.o" \
  "$SRC/build-afl/src/libbenchmark.a" -lpthread -lm -o "$SRC/cli_fuzz"

# 3) upstream's own test suite (output_test-based tests AND the add_gtest unit tests, linked against
#    the image's googletest) with NORMAL flags, for mayhem/test.sh
cmake -S "$SRC" -B "$SRC/build-tests" "${COMMON_CMAKE[@]}" -DCMAKE_BUILD_TYPE=Release \
  -DBENCHMARK_ENABLE_TESTING=ON -DBENCHMARK_ENABLE_GTEST_TESTS=ON \
  -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS"
cmake --build "$SRC/build-tests" -j"$MAYHEM_JOBS"
