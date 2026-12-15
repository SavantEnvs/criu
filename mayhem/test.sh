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

# Runs what mayhem/build.sh left in mayhem/out/oracle/ (upstream's normal flags).
O="$SRC/mayhem/out/oracle"
for b in unittest criu compel-host-bin; do
  [ -x "$O/$b" ] || { echo "missing $O/$b — run mayhem/build.sh first" >&2; emit_ctrf criu-mayhem 0 1; exit 1; }
done
W=$(mktemp -d "${TMPDIR:-/tmp}/criu-test.XXXXXX"); trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# 1) upstream's unit tests (criu/unittest/unit.c: bfd, bwrite, pagemap offsets, plugin
#    options, extmem, config parse_statement). They assert() internally and print "OK" at
#    the end; the negative cases log known errors, which are checked too.
out=$(cd "$W" && "$O/unittest" 2>&1); rc=$?
if [ $rc -eq 0 ] && grep -qx 'OK' <<<"$out" \
   && grep -q "Invalid plugin option 'example' (expected PLUGIN.NAME\[=VALUE\])" <<<"$out"; then
  ok "criu unittest"; else bad "criu unittest (rc=$rc)"; echo "$out" | tail -5; fi

# 2) criu --version reports its version
out=$("$O/criu" --version 2>&1)
if grep -qE '^Version: [0-9]+\.[0-9]+' <<<"$out"; then ok "criu --version"; else bad "criu --version"; fi

# 3) config parser rejects an unknown option by name
printf 'tcp-close\nno-such-opt\n' > "$W/bad.conf"
out=$(cd "$W" && "$O/criu" --config bad.conf check 2>&1); rc=$?
if [ $rc -ne 0 ] && grep -q "unrecognized option '--no-such-opt'" <<<"$out"; then
  ok "config: unknown option rejected"; else bad "config: unknown option (rc=$rc)"; fi

# 4) config parser rejects a malformed statement (unterminated quote)
printf 'log-file "unterminated\n' > "$W/quote.conf"
out=$(cd "$W" && "$O/criu" --config quote.conf check 2>&1); rc=$?
if [ $rc -ne 0 ] && grep -q "Unsupported configuration file format" <<<"$out"; then
  ok "config: malformed quote rejected"; else bad "config: malformed quote (rc=$rc)"; fi

# 5) a valid config is accepted and criu proceeds to the check itself (no usage error)
cp "$SRC/mayhem/criu-config/testsuite/basic.conf" "$W/good.conf"
out=$(cd "$W" && "$O/criu" --config good.conf check 2>&1)
if ! grep -q "Usage:\|unrecognized option\|Unsupported configuration" <<<"$out" \
   && grep -qE "CAP_SYS_ADMIN|Looks good|check" <<<"$out"; then
  ok "config: valid options accepted"; else bad "config: valid options"; echo "$out" | tail -3; fi

# 6) compel hgen: golden header for a fixed parasite object
(cd "$SRC/mayhem/compel-host-bin/testsuite" && "$O/compel-host-bin" hgen -f parasite.built-in.o -p pre -o "$W/parasite.h") >/dev/null 2>&1
if [ -s "$W/parasite.h" ] && diff -q "$SRC/mayhem/test-data/parasite.h" "$W/parasite.h" >/dev/null; then
  ok "compel hgen golden header"; else bad "compel hgen golden header"; fi

# 7) upstream's test/others/config-file/run.sh number checks (expect_bad_arg/expect_good_arg),
#    ported as-is against the oracle criu. They fail or pass in option parsing, before
#    check_caps, so they need no privileges. run.sh itself is not run: it creates /etc/criu
#    (root), and the rest of it only checks that criu exits with 0 or 1.
skip=0
skp() { echo "SKIP: $1"; skip=$((skip+1)); }
expect_bad_arg() {
  local out rc
  out=$(cd "$W" && "$O/criu" check "$@" 2>&1); rc=$?
  if [ $rc -eq 1 ] && grep -q "invalid argument for" <<<"$out"; then
    ok "config-file: rejects $*"; else bad "config-file: did not reject $* (rc=$rc)"; fi
}
expect_good_arg() {
  local out
  out=$(cd "$W" && "$O/criu" check "$@" 2>&1)
  if ! grep -q "invalid argument for" <<<"$out"; then
    ok "config-file: accepts $*"; else bad "config-file: rejected $*"; fi
}
expect_bad_arg -t 12x
expect_bad_arg -v4x
expect_bad_arg --close 3x
expect_bad_arg --close -1
expect_bad_arg --port 99999
expect_bad_arg --timeout 5x
expect_bad_arg --timeout -5
expect_bad_arg --ps-socket 1x
expect_bad_arg --ps-socket -1
expect_bad_arg --status-fd 3x
expect_bad_arg --status-fd -1
expect_good_arg -t 1
expect_good_arg -v4
expect_good_arg --close 99
expect_good_arg --port 20000
expect_good_arg --timeout 5

# Checks that need privileges this image does not have are SKIPPED (counted in CTRF), decided
# from /proc/self/status, never from the program's output:
#  - run.sh's --cgroup-props checks go through `criu dump`, which stops at check_caps
#    (crtools.c) without CAP_SYS_ADMIN (bit 21) or CAP_CHECKPOINT_RESTORE (bit 40).
#  - compel/test infects a ptraced child: compel sets PTRACE_O_SUSPEND_SECCOMP when the
#    victim runs under seccomp (compel/src/lib/ptrace.c, needs CAP_SYS_ADMIN), and always
#    setns()es into the victim's netns (compel/src/lib/infect.c, needs CAP_SYS_ADMIN).
capeff=$(awk '/^CapEff:/{print $2}' /proc/self/status)
seccomp=$(awk '/^Seccomp:/{print $2}' /proc/self/status)
cap_admin=$(( (0x${capeff:-0} >> 21) & 1 ))
cap_cr=$(( (0x${capeff:-0} >> 40) & 1 ))

cgp_prefix=$'"cpu":\n - "strategy": "replace"\n - "properties": '
cgp_cases=(bad "${cgp_prefix}[\"cpu.shares\","
           bad "${cgp_prefix}[\"cpu.shares\", \"cpu.cfs_quota_us"
           good "${cgp_prefix}[\"cpu.shares\", \"cpu.cfs_quota_us\"]"
           good "${cgp_prefix}[]")
for ((i = 0; i < ${#cgp_cases[@]}; i += 2)); do
  kind=${cgp_cases[i]} props=${cgp_cases[i+1]}
  if [ "$cap_admin" = 1 ] || [ "$cap_cr" = 1 ]; then
    errs=$(cd "$W" && "$O/criu" dump -t 2147483647 --cgroup-props "$props" 2>&1 | grep "Error.*cg-prop: ")
    if [ "$kind" = bad ]; then
      grep -q "Expected property name" <<<"$errs" && ok "cgroup-props: rejects case $((i/2+1))" \
        || bad "cgroup-props: did not reject case $((i/2+1))"
    else
      [ -z "$errs" ] && ok "cgroup-props: accepts case $((i/2+1))" || bad "cgroup-props: rejected case $((i/2+1))"
    fi
  else
    skp "cgroup-props case $((i/2+1)) (criu dump needs CAP_SYS_ADMIN or CAP_CHECKPOINT_RESTORE)"
  fi
done

# 8) upstream's compel/test: each spy forks its victim, infects it with a compel parasite,
#    checks the result and prints "All OK". fdspy is the exception: its check_pipe_ends()
#    writes 2 bytes and then reads 4, so it always prints "Something went WRONG" yet exits 0
#    (upstream CI only checks the exit code). For fdspy the assertion is the line printed once
#    the fd stolen from the victim is verified to be the same pipe (st_dev/st_ino).
declare -A compel_ok=([fdspy]='Check pipe ends are connected' [infect]='All OK' [rsys]='All OK' [stack]='All OK')
for t in fdspy infect rsys stack; do
  d="$O/compel-test/$t"
  [ -x "$d/spy" ] && [ -x "$d/victim" ] || { bad "compel/test/$t: not built"; continue; }
  if [ "$cap_admin" = 1 ]; then
    out=$(cd "$d" && ./spy 2>&1); rc=$?
    if [ $rc -eq 0 ] && grep -qx "${compel_ok[$t]}" <<<"$out"; then ok "compel/test/$t"
    else bad "compel/test/$t (rc=$rc)"; echo "$out" | tail -3; fi
  else
    skp "compel/test/$t (compel needs CAP_SYS_ADMIN for setns into the victim's netns$([ "${seccomp:-0}" != 0 ] && echo " and to suspend its seccomp filter"))"
  fi
done

# 9) upstream's crit/pycriu unit tests (test/others/crit/, run by upstream CI through
#    `make -C test/others/crit run`): 5 explore, 16 transaction and 9 compression cases. They
#    write synthetic images with pycriu.images into a tempdir and decode them with crit, so
#    they need no privileges. The crit test.sh around them is not run: it needs `criu dump`.
#    pycriu/crit (with the protoc-generated *_pb2 modules) come from build.sh's oracle stage,
#    which stashes lib/pycriu and crit/crit under mayhem/out/oracle/py/{lib,crit}. PYTHONPATH
#    is exported because crit_explore_tests.py runs `python -m crit` as a subprocess.
#    The unittest modules count each case from unittest's -v lines ("<test> ... ok|FAIL|
#    ERROR|skipped"), and the "Ran N tests" total must match the number of lines parsed.
PY="$O/py"
[ -f "$PY/lib/pycriu/images/pb.py" ] && [ -d "$PY/crit/crit" ] \
  || { bad "crit tests: $PY not built (run mayhem/build.sh)"; PY=; }
T="$SRC/test/others/crit"
# crit_explore_tests and crit_transaction_tests are unittest modules.
for f in crit_explore_tests crit_transaction_tests; do
  [ -n "$PY" ] || break
  out=$(cd "$W" && PYTHONPATH="$PY/lib:$PY/crit" python3 "$T/$f.py" -v 2>&1); rc=$?
  ran=$(sed -nE 's/^Ran ([0-9]+) tests? in .*/\1/p' <<<"$out" | tail -1)
  n=0
  while IFS= read -r line; do
    name=${line%% ... *}; res=${line##* ... }
    n=$((n+1))
    case "$res" in
      ok|"expected failure") ok "crit/$f: $name" ;;
      skipped*)              skp "crit/$f: $name ($res)" ;;
      *)                     bad "crit/$f: $name ($res)" ;;
    esac
  done < <(grep -E ' \.\.\. (ok|FAIL|ERROR|skipped.*|expected failure|unexpected success)$' <<<"$out")
  if [ -z "$ran" ] || [ "$ran" -eq 0 ] || [ "$ran" -ne "$n" ] || { [ $rc -ne 0 ] && ! grep -qE '^FAILED' <<<"$out"; }; then
    bad "crit/$f: suite did not run cleanly (rc=$rc, ran=${ran:-none}, parsed=$n)"; echo "$out" | tail -15
  elif [ $rc -ne 0 ]; then
    echo "$out" | sed -n '/^=\{10,\}/,$p' | head -60
  fi
done
# crit_compression_tests.py is plain test_* functions with asserts, called in turn by its
# main(), which stops at the first failure. Each function runs in its own interpreter
# (cwd = scratch dir, as its TemporaryDirectory(dir=".") expects) and counts as one case.
if [ -n "$PY" ]; then
  f=crit_compression_tests
  mapfile -t cases < <(sed -nE 's/^def (test_[A-Za-z0-9_]+)\(\):.*/\1/p' "$T/$f.py")
  [ ${#cases[@]} -gt 0 ] || bad "crit/$f: no test_* functions found"
  for c in "${cases[@]}"; do
    out=$(cd "$W" && PYTHONPATH="$PY/lib:$PY/crit:$T" python3 -c \
      'import sys, crit_compression_tests as m; getattr(m, sys.argv[1])()' "$c" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then ok "crit/$f: $c"; else bad "crit/$f: $c (rc=$rc)"; echo "$out" | tail -8; fi
  done
fi

# 10) upstream's compression-benchmark unit tests (test/others/compression/benchmark: the
#     Makefile's `unit` target, run by upstream CI via `make ... run`): 62 test_config and 10
#     test_cuda_migration cases, stdlib + unittest.mock only. run.sh (the `run` half) is not
#     run: it checkpoints a live workload. test_config.py's one pycriu case puts the in-tree
#     lib/ first on sys.path, whose pycriu has no generated *_pb2 modules after mrproper, so
#     the oracle's stashed pycriu is imported first and that cached package is the one used.
#     Each case is counted from unittest's -v lines (stderr) and cross-checked against
#     "Ran N"; the cases' own progress prints go to stdout, which would split those lines.
B="$SRC/test/others/compression/benchmark"
for f in test_config test_cuda_migration; do
  if [ -n "$PY" ]; then pre='import pycriu.images'; else pre='pass'; fi
  out=$(cd "$W" && PYTHONPATH="$PY/lib" python3 -c \
    "$pre"$'\nimport runpy, sys\nsys.argv = [sys.argv[1], "-v"]\nrunpy.run_path(sys.argv[0], run_name="__main__")' \
    "$B/$f.py" 2>&1 >/dev/null); rc=$?
  ran=$(sed -nE 's/^Ran ([0-9]+) tests? in .*/\1/p' <<<"$out" | tail -1)
  n=0
  while IFS= read -r line; do
    name=${line%% ... *}; res=${line##* ... }
    n=$((n+1))
    case "$res" in
      ok|"expected failure") ok "benchmark/$f: $name" ;;
      skipped*)              skp "benchmark/$f: $name ($res)" ;;
      *)                     bad "benchmark/$f: $name ($res)" ;;
    esac
  done < <(grep -E ' \.\.\. (ok|FAIL|ERROR|skipped.*|expected failure|unexpected success)$' <<<"$out")
  if [ -z "$ran" ] || [ "$ran" -eq 0 ] || [ "$ran" -ne "$n" ] || { [ $rc -ne 0 ] && ! grep -qE '^FAILED' <<<"$out"; }; then
    bad "benchmark/$f: suite did not run cleanly (rc=$rc, ran=${ran:-none}, parsed=$n)"; echo "$out" | tail -15
  elif [ $rc -ne 0 ]; then
    echo "$out" | sed -n '/^=\{10,\}/,$p' | head -60
  fi
done

# 11) upstream's amdgpu topology-remap unit test (plugins/amdgpu/tests/test_topology_remap.c,
#     run by upstream CI): 9 GPU-topology mapping cases on synthetic topologies, 2 of them
#     expected to fail mapping. Each case runs on its own and counts once; the binary prints
#     "Test <n>: PASS" when the result matches the expectation.
if [ -x "$O/test_topology_remap" ]; then
  for i in 0 1 2 3 4 5 6 7 8; do
    out=$("$O/test_topology_remap" "$i" 2>&1); rc=$?
    if [ $rc -eq 0 ] && grep -q "Test $i: PASS" <<<"$out"; then ok "amdgpu/test_topology_remap $i"
    else bad "amdgpu/test_topology_remap $i (rc=$rc)"; echo "$out" | tail -5; fi
  done
  # Out of range: the test's own usage error (exit 2) proves it has exactly 9 cases.
  "$O/test_topology_remap" 9 >/dev/null 2>&1; rc=$?
  if [ $rc -eq 2 ]; then ok "amdgpu/test_topology_remap: 9 cases"; else bad "amdgpu/test_topology_remap: case 9 rc=$rc"; fi
else
  bad "amdgpu/test_topology_remap: not built"
fi

# 12) upstream's soccr/test (run-ci-tests.sh: `make -C soccr/test` -> local.sh -> `make test`):
#     tcp-conn and tcp-conn-v6 save a live TCP connection with libsoccr and restore it on a
#     new socket, and run.py restores both ends with tcp-constructor and checks the md5 of
#     the data each side receives ("PASS"). TCP_REPAIR needs CAP_NET_ADMIN (bit 12), and
#     the private netns upstream runs them in needs CAP_SYS_ADMIN, so without both they are
#     SKIPPED (decided from CapEff).
cap_net=$(( (0x${capeff:-0} >> 12) & 1 ))
S="$O/soccr-test"
for c in tcp-conn tcp-conn-v6 tcp-constructor; do
  if [ ! -x "$S/$c" ]; then bad "soccr/test/$c: not built"; continue; fi
  if [ "$cap_net" = 1 ] && [ "$cap_admin" = 1 ]; then
    if [ "$c" = tcp-constructor ]; then
      out=$(cd "$S" && timeout 120 unshare -n sh -c 'ip link set up dev lo && python3 run.py ./tcp-constructor' 2>&1); rc=$?
      if [ $rc -eq 0 ] && grep -qx PASS <<<"$out"; then ok "soccr/test/$c"; else bad "soccr/test/$c (rc=$rc)"; echo "$out" | tail -5; fi
    else
      out=$(cd "$S" && timeout 120 unshare -n sh -c "ip link set up dev lo && ./$c" 2>&1); rc=$?
      if [ $rc -eq 0 ] && ! grep -qi 'error\|failed' <<<"$out"; then ok "soccr/test/$c"; else bad "soccr/test/$c (rc=$rc)"; echo "$out" | tail -5; fi
    fi
  else
    skp "soccr/test/$c (TCP_REPAIR needs CAP_NET_ADMIN, and its private netns CAP_SYS_ADMIN)"
  fi
done

# 13) upstream's cuda-checkpoint unit tests (run-ci-tests.sh on x86_64: `make -C
#     test/cuda-checkpoint test`), with that target's environment: the mock libcuda.so.1 on
#     LD_LIBRARY_PATH and the mock cuda-checkpoint on PATH. Both mkdtemp under $TMPDIR, and
#     the guard test clears PTRACE_O_SUSPEND_SECCOMP itself so it runs unprivileged.
#     - cuda-device-map-test asserts internally and exits 0: one case.
#     - cuda-backend-guard-test <name> runs that case on both backends (driver + CLI) and
#       prints "CUDA backend guard regression tests PASS". An unknown name also passes, so
#       the names come from upstream's own driver_cases[]/cli_cases[] arrays plus the two
#       isolated cases (unseized, sibling), and their count (26) is checked as well.
#     All of them pass with CapEff 0, so nothing here is skipped.
C="$O/cuda-checkpoint"
CG="$SRC/test/cuda-checkpoint/backend-guard.c"
if [ "$(uname -m)" != x86_64 ]; then
  skp "cuda-checkpoint tests (upstream runs them on x86_64 only)"
elif [ ! -x "$C/cuda-device-map-test" ] || [ ! -x "$C/cuda-backend-guard-test" ] \
     || [ ! -x "$C/cuda-checkpoint" ] || [ ! -f "$C/libcuda.so.1" ]; then
  bad "cuda-checkpoint tests: not built"
else
  out=$(cd "$W" && LD_LIBRARY_PATH="$C${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        "$C/cuda-device-map-test" 2>&1); rc=$?
  if [ $rc -eq 0 ]; then ok "cuda-checkpoint/cuda-device-map-test"
  else bad "cuda-checkpoint/cuda-device-map-test (rc=$rc)"; echo "$out" | tail -5; fi
  mapfile -t gcases < <(
    { sed -n '/const char \*\(driver\|cli\)_cases\[\] = {/,/NULL };/p' "$CG" | grep -oE '"[a-z-]+"' | tr -d '"'
      grep -oE 'strcmp\(argv\[1\], "[a-z-]+"\)' "$CG" | grep -oE '"[a-z-]+"' | tr -d '"'
    } | awk '!seen[$0]++')
  if [ ${#gcases[@]} -eq 26 ]; then ok "cuda-checkpoint/cuda-backend-guard-test: 26 cases"
  else bad "cuda-checkpoint/cuda-backend-guard-test: ${#gcases[@]} cases, expected 26"; fi
  for c in "${gcases[@]}"; do
    out=$(cd "$W" && PATH="$C:$PATH" LD_LIBRARY_PATH="$C${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
          timeout 120 "$C/cuda-backend-guard-test" "$c" 2>&1); rc=$?
    if [ $rc -eq 0 ] && grep -qx 'CUDA backend guard regression tests PASS' <<<"$out"; then
      ok "cuda-checkpoint/cuda-backend-guard-test $c"
    else bad "cuda-checkpoint/cuda-backend-guard-test $c (rc=$rc)"; echo "$out" | tail -5; fi
  done
fi

emit_ctrf criu-mayhem "$pass" "$fail" "$skip"
