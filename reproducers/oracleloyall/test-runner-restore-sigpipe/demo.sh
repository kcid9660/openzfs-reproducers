#!/bin/bash
# demo.sh -- openzfs/zfs#20318 (@oracleloyall, issue #20317): since #20085
# (7f962804b8), test-runner -L (zfs-tests.sh passes it by default) starts each
# test through a short Python program, RECORD_PGID, which writes the test's
# process group for the leak check and then calls os.execvp(). Python
# ignores SIGPIPE and SIGXFSZ at start-up and exec keeps ignored signals
# ignored (subprocess.Popen() resets them, os.execvp() doesn't), so every
# test runs with both ignored. A ZTS function that writes into a pipeline
# whose reader has exited, and calls log_fail on the error, then runs the
# test's cleanup in the pipeline's subshell instead of dying of SIGPIPE:
# block_cloning_resilver_free's `kstat dbgmsg | grep -q` destroys its pool
# mid-test that way ("cannot open ...: no such pool"). The PR resets
# SIGPIPE, SIGXFSZ (and SIGXFZ where it exists) to SIG_DFL before the exec.
#
# The demo runs each build's own tests/test-runner/bin/test-runner.py (the
# repro image: master 7f962804b8's; the fixed image: the PR head's) with
# -L, as root, on /demo/t.run with two tests (/demo/tests):
#   sigpipe_subshell  the dbgmsg pattern: 20 times `producer | grep -q X`,
#                     where producer runs awk over 100000 lines and calls
#                     the real log_fail (that build's logapi.shlib) when awk
#                     fails; it logs the test shell's SigIgn and counts the
#                     cleanups that ran in a pipeline subshell
#   leave_process     leaves `sleep 300` in its process group, which the -L
#                     check must report: what #20085's RECORD_PGID is for
# The -L script is /demo/leakcheck.sh, a stand-in for zfs_hygiene.py's
# process check; /demo/stubs/sudo drops sudo's options (the VM is root).
# The OpenZFS modules of the build are loaded but not used: this is the
# test runner. About 20 seconds.
#   repro: SigIgn 0000000001001000, the cleanup runs in pipeline subshells
#          (about 20 of 20), sigpipe_subshell FAILs -> RESULT BUG
#   fixed: SigIgn 0000000000000000, no cleanup in a subshell, PASS -> RESULT OK
#   both:  the leak check reports the sleep left in leave_process's group
set -u
. /etc/demo-env 2>/dev/null
build=${DEMO_BUILD:-${1:-repro}}
P=$(ls -d /demo/payload/*/"$build" 2>/dev/null | head -1)
[ -n "$P" ] && [ -f "$P/test-runner.py" ] || { echo "RESULT ERROR: no test runner for build '$build'"; exit 2; }
echo "# $build build: $(cat "$P/SOURCES.txt")"
echo "# RECORD_PGID in this runner (the program each test is exec'd from):"
sed -n '/^RECORD_PGID/,/execvp/p' "$P/test-runner.py" | sed 's/^/    /'
echo "# runfile /demo/t.run:"; sed 's/^/    /' /demo/t.run
W=/tmp/zts-run; rm -rf "$W" /tmp/zts-out; mkdir -p "$W"; cd "$W"
export ZTS_LIB=$P PATH=/demo/stubs:$PATH
echo; echo "=== python3 $P/test-runner.py -c /demo/t.run -o /tmp/zts-out -L /demo/leakcheck.sh"
timeout 100 python3 "$P/test-runner.py" -c /demo/t.run -o /tmp/zts-out -L /demo/leakcheck.sh 2>&1 | sed 's/^/    /'
out=$(ls -d /tmp/zts-out/*/ 2>/dev/null | head -1)
sub=$(find "$out" -path '*sigpipe_subshell/stdout' | head -1)
echo; echo "=== sigpipe_subshell, its output:"
sed 's/^[0-9:.]* //' "$sub" 2>/dev/null | awk '/^awk: / { n[$0]++; next } { print "    " $0 } END { for (l in n) printf "    (%d lines \"%s\": awk got EPIPE, not SIGPIPE)\n", n[l], l }' | head -40
echo; echo "=== leaks file (what the -L check reported):"
sed 's/^/    /' "$W/leaks" "$out/leaks" 2>/dev/null | sort -u
r1=$(grep -h 'Test: /demo/tests/sigpipe_subshell ' "$out/log" 2>/dev/null | grep -o '\[[A-Z]*\]$')
leak=$(cat "$W/leaks" "$out/leaks" 2>/dev/null | grep -c 'leave_process: process .* left running')
ign=SigIgn=$(grep -ho 'SigIgn:[[:space:]]*[0-9a-f]*' "$sub" 2>/dev/null | head -1 | grep -o '[0-9a-f]*$')
sub_n=$(grep -ho 'of 20 pipelines, [0-9]*' "$sub" 2>/dev/null | grep -o '[0-9]*$')
echo
echo "# summary: sigpipe_subshell ${r1:-NONE} (test shell ${ign:-SigIgn=?}; cleanups in a pipeline subshell: ${sub_n:-?}/20); leave_process's leftover process reported by -L: $([ "$leak" -gt 0 ] && echo yes || echo NO)"
if [ "$leak" -eq 0 ]; then
	echo "RESULT ERROR: the -L check did not report the process leave_process left (RECORD_PGID broken?)"; exit 2
elif [ "$r1" = "[FAIL]" ]; then
	echo "RESULT BUG: tests run with SIGPIPE ignored ($ign): log_fail ran the test's cleanup in a pipeline subshell ${sub_n}/20 times ($build build)"; exit 1
elif [ "$r1" = "[PASS]" ]; then
	echo "RESULT OK: tests run with SIGPIPE at its default ($ign): the pipeline subshell died of SIGPIPE, the cleanup never ran there; -L still reports the leftover process ($build build)"; exit 0
fi
echo "RESULT ERROR: unexpected sigpipe_subshell result '${r1:-none}' ($build build)"; exit 2
