#!/usr/bin/env bash
#
# mayhem/build.sh — build criu's fuzz targets and its unit-test oracle.
#
# criu builds in-tree (objects next to sources), so the two configurations run one
# after the other, each from `make mrproper`:
#   1) ORACLE: plain build with upstream's normal flags; criu/unittest/unittest, criu,
#      compel-host-bin, compel/test, soccr/test, test/cuda-checkpoint, amdgpu's
#      test_topology_remap and the
#      generated pycriu/crit Python packages are stashed in mayhem/out/oracle/ for test.sh.
#   2) FUZZ: the same tree rebuilt with ASAN=1, where upstream's CFLAGS-ASAN hook carries
#      $SANITIZER_FLAGS + SanCov. criu/pie and compel/plugins filter CFLAGS-ASAN out on
#      purpose (they are freestanding parasite blobs), so only the host code is instrumented.
# Outputs (mayhem/out/, gitignored):
#   compel-host-bin        file target  (ELF relocatable parser, `compel hgen`)
#   criu-config            file target  (`criu --config @@ check`: config-file parser)
#   criu-swrk              file target  (RPC request -> `criu swrk <fd>`), criu's main renamed
#   fuzz_criu_set_parent_images(+ -standalone)  libFuzzer on libcriu
set -euo pipefail

[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"
OUT="$SRC/mayhem/out"
mkdir -p "$OUT/oracle"
# Upstream's Makefile reads CFLAGS/LDFLAGS from the environment; keep them out of both builds.
unset CFLAGS CXXFLAGS LDFLAGS
MK=(make -j"$MAYHEM_JOBS" CC="$CC" HOSTCC="$CC" WERROR=0)

# ---- 1) oracle build (upstream's normal flags) ---------------------------------------
"${MK[@]}" mrproper >/dev/null
"${MK[@]}" USERCFLAGS="$COVERAGE_FLAGS" criu compel
# `make unittest` builds criu/unittest/unittest and runs it; build it without running.
"${MK[@]}" USERCFLAGS="$COVERAGE_FLAGS" -f Makefile criu/unittest/unittest 2>/dev/null \
  || "${MK[@]}" USERCFLAGS="$COVERAGE_FLAGS" unittest >/dev/null
cp -f criu/unittest/unittest criu/criu compel/compel-host-bin "$OUT/oracle/"
# pycriu + crit for upstream's crit unit tests (test/others/crit/*_tests.py, run by test.sh):
# `make lib crit` generates lib/pycriu/images/*_pb2.py with protoc, plus magic.py, pb.py and
# crit/version.py. `make mrproper` below deletes those generated modules again, so the two
# Python packages are stashed whole in mayhem/out/oracle/py/ (lib/ and crit/ mirror the tree).
"${MK[@]}" USERCFLAGS="$COVERAGE_FLAGS" lib crit >/dev/null
rm -rf "$OUT/oracle/py"; mkdir -p "$OUT/oracle/py/lib" "$OUT/oracle/py/crit"
cp -a lib/pycriu "$OUT/oracle/py/lib/"
cp -a crit/crit "$OUT/oracle/py/crit/"
# upstream's compel/test suites (run-ci-tests.sh: `make -C compel/test`): build each spy +
# victim with upstream's own Makefiles (gcc, their CFLAGS), stash them for test.sh, and clean
# up again. test.sh runs them only where ptrace infection is permitted (see there).
for t in fdspy infect rsys stack; do
  make -C "compel/test/$t" clean >/dev/null
  make -C "compel/test/$t" >/dev/null
  mkdir -p "$OUT/oracle/compel-test/$t"
  cp -f "compel/test/$t/spy" "compel/test/$t/victim" "$OUT/oracle/compel-test/$t/"
  make -C "compel/test/$t" clean >/dev/null
done
# upstream's amdgpu topology-remap unit test (run-ci-tests.sh: `make -C plugins/amdgpu
# test_topology_remap && ./plugins/amdgpu/test_topology_remap`): plain C, -DCOMPILE_TESTS,
# no device access. Stashed for test.sh.
make -C plugins/amdgpu CC="$CC" test_topology_remap >/dev/null
cp -f plugins/amdgpu/test_topology_remap "$OUT/oracle/"
make -C plugins/amdgpu amdgpu_plugin_test_clean >/dev/null
# upstream's soccr/test (run-ci-tests.sh: `make -C soccr/test`): the TCP_REPAIR
# save/restore programs, linked against the oracle's soccr/libsoccr.a. test.sh runs them only
# with CAP_NET_ADMIN + CAP_SYS_ADMIN (TCP_REPAIR and a private netns).
make -C soccr/test CC="$CC" tcp-constructor tcp-conn tcp-conn-v6 >/dev/null
rm -rf "$OUT/oracle/soccr-test"; mkdir -p "$OUT/oracle/soccr-test"
cp -f soccr/test/tcp-constructor soccr/test/tcp-conn soccr/test/tcp-conn-v6 \
  soccr/test/run.py soccr/test/tcp-test.py "$OUT/oracle/soccr-test/"
make -C soccr/test clean >/dev/null
# upstream's cuda-checkpoint unit tests (run-ci-tests.sh on x86_64: `make -C
# test/cuda-checkpoint test`): cuda-device-map-test and cuda-backend-guard-test, run against
# the mock libcuda.so.1 / cuda-checkpoint built next to them. They link the oracle's
# compel/libcompel.a and plugins/cuda/cuda.pb-c.c (protoc-c). Stashed for test.sh.
make -C test/cuda-checkpoint CC="$CC" cuda-checkpoint libcuda.so.1 unsupported/libcuda.so.1 \
  cuda-device-map-test cuda-backend-guard-test >/dev/null
C="$OUT/oracle/cuda-checkpoint"
rm -rf "$C"; mkdir -p "$C/unsupported"
cp -f test/cuda-checkpoint/{cuda-checkpoint,libcuda.so.1,cuda-device-map-test,cuda-backend-guard-test} "$C/"
cp -f test/cuda-checkpoint/unsupported/libcuda.so.1 "$C/unsupported/"
make -C test/cuda-checkpoint clean >/dev/null

# ---- 2) fuzz build (sanitizers + SanCov on criu, compel and libcriu) ------------------
# -fno-sanitize=alignment: UBSan's alignment check fires on every valid input in two places
# that pack data at unaligned offsets by design: compel's ELF relocator patches 32-bit
# displacements inside x86 code (compel/src/lib/handle-elf-host.c:584, which breaks the build
# itself), and criu's early log buffer stores struct early_log_hdr {u16 level, len} right after
# each variable-length message (criu/log.c:336, hit by every criu-config/criu-swrk input
# before any parsing). Scoping it to compel alone was tried and every seed then trips log.c.
# ASan and the rest of UBSan stay on and halting.
#
# -include stddef.h: include/common/compiler.h falls back to its own
# offsetof, ((size_t)&((TYPE *)0)->MEMBER), unless offsetof is already defined. UBSan's
# null check reports that idiom as "member access within null pointer" on every
# container_of/list_entry, so the first list walk aborted every input (e.g. bfd.c:76
# under cr_check). With stddef.h forced in, the guard picks the compiler's
# __builtin_offsetof, which computes the same value. No sanitizer check is turned off.
FUZZ_CFLAGS="$SANITIZER_FLAGS -fno-sanitize=alignment -fsanitize=fuzzer-no-link -include stddef.h"
"${MK[@]}" mrproper >/dev/null
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.c -o "$OUT/lsan_off.o"
# criu/util.c already defines __lsan_is_turned_off under ASan (upstream's own hook), so
# criu and criu-swrk use that one; mayhem/lsan_off.c goes into the other binaries only.
# compel-host-bin is a host program built with HOSTCFLAGS (= USERCFLAGS here), so the fuzz
# flags go in USERCFLAGS too; pie/plugins filter every CFLAGS-ASAN word back out.
"${MK[@]}" ASAN=1 CFLAGS-ASAN="$FUZZ_CFLAGS" USERCFLAGS="$FUZZ_CFLAGS $DEBUG_FLAGS" V=1 \
  criu compel lib/c/libcriu.a > "$OUT/fuzz-build.log" 2>&1 || { tail -50 "$OUT/fuzz-build.log"; exit 1; }

# compel-host-bin: relink upstream's link line with the LSan-off hook added.
link=$(grep -E -- '-o compel/compel-host-bin$' "$OUT/fuzz-build.log" | tail -1)
[ -n "$link" ] || { echo "compel-host-bin link line not found in build log" >&2; exit 1; }
eval "${link% -o compel/compel-host-bin} $OUT/lsan_off.o -o $OUT/compel-host-bin"

# criu-swrk / criu-config: upstream's exact link line for criu/criu, with criu's main renamed
# to criu_main (objcopy) and a small wrapper main from mayhem/ linked in front of it.
link=$(grep -E -- '-o criu/criu$' "$OUT/fuzz-build.log" | tail -1)
[ -n "$link" ] || { echo "criu link line not found in build log" >&2; exit 1; }
objcopy --redefine-sym main=criu_main criu/built-in.o "$OUT/criu-main.o"
link=${link% -o criu/criu}
for t in swrk config; do
  $CC $FUZZ_CFLAGS $DEBUG_FLAGS -iquote . -iquote images -c "mayhem/${t}_main.c" -o "$OUT/${t}_main.o"
  eval "${link/ criu\/built-in.o / $OUT/criu-main.o $OUT/${t}_main.o } -o $OUT/criu-$t"
done

# libcriu harness (ported from the legacy integration).
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$OUT/standalone_main.o"
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE mayhem/fuzz_criu_set_parent_images.cpp \
  lib/c/libcriu.a "$OUT/lsan_off.o" -lprotobuf-c -o "$OUT/fuzz_criu_set_parent_images"
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS mayhem/fuzz_criu_set_parent_images.cpp "$OUT/standalone_main.o" \
  lib/c/libcriu.a "$OUT/lsan_off.o" -lprotobuf-c -o "$OUT/fuzz_criu_set_parent_images-standalone"

ls -l "$OUT"
