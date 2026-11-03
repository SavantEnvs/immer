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

# immer is a header-only C++ library; the fuzz harnesses are extra/fuzzer/*.cpp (the same set OSS-Fuzz builds
# via `make fuzzers`; extra/fuzzer/persist needs cereal and is not part of it). They are compiled directly
# with the flags upstream's CMake gives them, so no configure state is needed and the sanitized objects live
# in the gitignored build-fuzz/.
FUZZ_OUT="$SRC/build-fuzz"
mkdir -p "$FUZZ_OUT"

IMMER_DEFS=(-DIMMER_THROW_ON_INVALID_STATE=1 -DIMMER_HAS_LIBGC=1 -DIMMER_CXX_STANDARD=14
            -DIMMER_NO_FREE_LIST=0 -DIMMER_NO_THREAD_SAFETY=0 -DIMMER_SLOW_TESTS=0 -DFMT_HEADER_ONLY=1)
# -fno-sanitize=object-size: the *-gc harnesses allocate nodes through libgc's alloc_size-annotated GC_malloc and
# placement-new a node_t (a union, sized for its largest kind) into a smaller leaf/inner allocation by design;
# the object-size check flags that constructor call on every input, including the empty one. ASan and the
# rest of UBSan stay on and halting.
CXXFLAGS_FUZZ=(-std=c++14 -O1 $SANITIZER_FLAGS -fno-sanitize=object-size $DEBUG_FLAGS "${IMMER_DEFS[@]}"
               -Qunused-arguments -Wno-unknown-warning-option -I"$SRC" -isystem "$SRC/tools/include")

# 2) Harness helpers: the LSan-off hook and the run-once driver (compiled as C so LLVMFuzzerTestOneInput keeps C linkage).
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$FUZZ_OUT/lsan_off.o"
$CC  $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$FUZZ_OUT/standalone_main.o"

build_harness() {
  local name
  name="$(basename "$1" .cpp)"
  # libFuzzer binary, then the standalone (non-fuzzer) run-once reproducer
  "$CXX" "${CXXFLAGS_FUZZ[@]}" $LIB_FUZZING_ENGINE "$1" "$FUZZ_OUT/lsan_off.o" -lgc -pthread -o "$FUZZ_OUT/$name"
  "$CXX" "${CXXFLAGS_FUZZ[@]}" "$1" "$FUZZ_OUT/standalone_main.o" "$FUZZ_OUT/lsan_off.o" -lgc -pthread -o "$FUZZ_OUT/$name-standalone"
}

pids=()
for src in "$SRC"/extra/fuzzer/*.cpp; do
  build_harness "$src" &
  pids+=($!)
  while [ "$(jobs -rp | wc -l)" -ge "$MAYHEM_JOBS" ]; do wait -n || true; done
done
for p in "${pids[@]}"; do wait "$p"; done

# 3) The project's own test suite (Catch2), NORMAL flags, independent of the sanitized build above.
#    Left in build-tests/test/ for mayhem/test.sh.
cmake -S "$SRC" -B "$SRC/build-tests" -G Ninja \
      -DCMAKE_C_COMPILER="$CC" -DCMAKE_CXX_COMPILER="$CXX" \
      -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS" -DCMAKE_EXE_LINKER_FLAGS="$COVERAGE_FLAGS" \
      -Dimmer_BUILD_EXAMPLES=OFF -Dimmer_BUILD_DOCS=OFF -Dimmer_BUILD_EXTRAS=OFF -DDISABLE_WERROR=ON
cmake --build "$SRC/build-tests" -j"$MAYHEM_JOBS" --target tests
