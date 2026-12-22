#!/bin/bash
# demo.sh -- block_cloning_resilver_free through the default ZTS runner
# (openzfs/zfs#20317). zfs-tests.sh runs every test through test-runner with
# -L (the zfs_hygiene.py leak check) unless -p is given. Since #20085
# (7f962804b8) -L starts each test through a short Python program,
# RECORD_PGID, which writes the test's process group and then calls
# os.execvp(): Python ignores SIGPIPE at start-up and exec keeps it ignored,
# so the test runs with SIGPIPE ignored.
#
# block_cloning_resilver_free waits for its resilver's traversal with
# `kstat dbgmsg | grep -q "scan complete for $pool txg "`. grep exits at
# the match; when more of dbgmsg follows than the pipe holds, kstat's awk
# writes into the closed pipe. With SIGPIPE ignored, awk gets EPIPE and
# exits 2 instead of dying, kstat calls log_fail, and log_fail runs the
# test's log_onexit cleanup in the pipeline's subshell: the cleanup destroys
# the pool while the test goes on, so its next command fails with
# "cannot open 'testpool1-...': no such pool".
#
# The demo runs the test unmodified, from this build's own commit, through
# this build's own tests/test-runner/bin/test-runner.py with
# -L callbacks/zfs_hygiene.py and the Linux TESTFAIL_CALLBACKS, as
# zfs-tests.sh does. A first one-line test (/demo/probe/sigign.ksh) prints
# the SigIgn mask of a test shell started by the same runner. To make the
# window certain (in CI the test fails only now and then), dbgmsg is made to
# grow fast from outside the test while it waits for the traversal: a
# watcher turns on debug messages (zfs_flags |= 1) and a write loop on a
# separate pool, dpload, while the test has its zinject read delay, and
# zfs_dbgmsg_maxsize is raised so that nothing is purged mid-read.
#   RESULT BUG  block_cloning_resilver_free FAILs with "no such pool"
#   RESULT OK   it PASSes
# About a minute. The end state of the test (zpool status -v of every pool,
# just before its cleanup) is in its output below: on the break the test's
# pool is already gone there (only dpload is left).
set -u
. /etc/demo-env 2>/dev/null
build=${DEMO_BUILD:-${1:-repro}}
P=$(ls -d /demo/payload/*/"$build" 2>/dev/null | head -1)
[ -n "$P" ] && [ -f "$P/test-runner.py" ] && [ -f "$P/zts-lib.sh" ] ||
    { echo "RESULT ERROR: no payload for build '$build'"; exit 2; }
export ZTS_S=$P/zts/$build
# shellcheck disable=SC1091
. "$P/zts-lib.sh"	# sets S, defines zts_env and oops_watch
echo "# $build build: $(cat "$P/SOURCES.txt")"
zts_env
ln -sf /demo/stubs/sudo "$B/sudo"
export TESTFAIL_CALLBACKS="$S/callbacks/zfs_dbgmsg.ksh:$S/callbacks/zfs_dmesg.ksh:$S/callbacks/zfs_mmp.ksh"
oops_watch
echo "# RECORD_PGID in this build's test runner (each test is exec'd from it with -L):"
sed -n '/^RECORD_PGID/,/execvp/p' "$P/test-runner.py" | sed 's/^/    /'
if grep -q 'SIG_DFL' "$P/test-runner.py"; then
	echo "# signal resets in this runner:"
	grep -n 'SIG_DFL\|SIGXFZ\|SIGPIPE' "$P/test-runner.py" | sed 's/^/    /'
fi

# the runfile: the probe, then the test with its group's setup and cleanup
# (test-runner writes next to a test: the probe runs from a writable copy)
mkdir -p /run/zts/probe && cp /demo/probe/sigign.ksh /run/zts/probe/
R=/run/zts/demo.run
{
	printf '[DEFAULT]\npre = setup\nquiet = False\npre_user = root\nuser = root\n'
	printf 'timeout = 600\npost_user = root\npost = cleanup\nfailsafe_user = root\n'
	printf "failsafe = callbacks/zfs_failsafe\noutputdir = /var/tmp/test_results\ntags = ['functional']\n\n"
	printf "[/run/zts/probe]\ntests = ['sigign']\npre =\npost =\ntags = ['functional']\n\n"
	while read -r d t pre post to; do
		[ "$pre" = - ] && pre=
		[ "$post" = - ] && post=
		printf "[%s]\ntests = ['%s']\npre = %s\npost = %s\ntimeout = %s\ntags = ['functional']\n\n" "$d" "$t" "$pre" "$post" "$to"
	done <"$S/tests.list"
} >"$R"
echo "# runfile $R:"; sed 's/^/    /' "$R"

# forcing the window, from outside the (unmodified) test: while the test
# has a zinject handler (its read delay, from just before the attach until
# the traversal wait is over), debug messages are on (zfs_flags |= 1,
# ZFS_DEBUG_DPRINTF) and a write loop runs on a separate small pool
# (dpload, in KEEP, so ZTS leaves it alone), so dbgmsg grows fast past the
# line the test waits for. zfs_dbgmsg_maxsize is raised to 256 MiB so that
# nothing is purged while kstat reads it (a reader that falls behind the
# purge gets EIO, a different failure). A watcher polls `zinject` (the
# handler list) every 0.1 s.
F=/sys/module/zfs/parameters/zfs_flags M=/sys/module/zfs/parameters/zfs_dbgmsg_maxsize
f0=$(cat "$F") m0=$(cat "$M")
echo $((256 << 20)) >"$M"
truncate -s 512M /run/dpload.img
zpool create -O mountpoint=/run/dpload -O compression=off dpload /run/dpload.img
export KEEP=dpload
(
	on=0 dd=
	trap '[ -n "$dd" ] && kill $dd 2>/dev/null; exit 0' TERM
	while :; do
		if zinject 2>/dev/null | grep -q testpool; then
			if [ $on = 0 ]; then
				echo $((f0 | 1)) >"$F"; on=1
				( while :; do dd if=/dev/zero of=/run/dpload/f bs=128k count=32 conv=fsync 2>/dev/null; done ) &
				dd=$!
				echo "    [watcher] zinject handler present: zfs_flags $f0 -> $(cat "$F"), write loop on dpload" >/dev/console
			fi
		elif [ $on = 1 ]; then
			kill $dd; wait $dd 2>/dev/null
			echo "$f0" >"$F"; on=0
			echo "    [watcher] no zinject handler: zfs_flags back to $f0, write loop stopped" >/dev/console
		fi
		sleep 0.1
	done
) &
LOAD=$!
echo "# forcing the window: zfs_dbgmsg_maxsize $m0 -> $(cat "$M"); dprintf on and a write loop on pool dpload while the test has a zinject handler (watcher pid $LOAD); the test is unmodified"
rm -rf /var/tmp/test_results
cmd=(python3 "$P/test-runner.py" -c "$R" -T functional -i "$S" -I 1 -L "$S/callbacks/zfs_hygiene.py")
echo; echo "=== ${cmd[*]}"
(cd /var/tmp && timeout 900 "${cmd[@]}") 2>&1 | sed 's/^/    /'
kill "$LOAD" 2>/dev/null; wait "$LOAD" 2>/dev/null
zpool destroy -f dpload; rm -f /run/dpload.img; echo "$m0" >"$M"
echo "$f0" >"$F"
out=/var/tmp/test_results/current
t=$(cut -d' ' -f2 "$S/tests.list" | head -1)
# test-runner writes merged only when a test wrote to both stdout and stderr
outf() { local f; f=$(find "$out/" -path "*/$1/merged" 2>/dev/null | head -1)
	[ -n "$f" ] || f=$(find "$out/" -path "*/$1/stdout" 2>/dev/null | head -1); echo "$f"; }
merged=$(outf "$t")
probe=$(outf sigign)
echo "# the probe's output: $(grep -h SigIgn "$probe" "$out/log" 2>/dev/null | head -1 | sed 's/^[0-9:.]* //' | tr -s '\t ' ' ')"
echo "# dbgmsg now: $(wc -l </proc/spl/kstat/zfs/dbgmsg 2>/dev/null) lines, $(wc -c </proc/spl/kstat/zfs/dbgmsg 2>/dev/null) bytes (zfs_dbgmsg_maxsize $(cat /sys/module/zfs/parameters/zfs_dbgmsg_maxsize 2>/dev/null))"
ign=$(grep -ho 'SigIgn:[[:space:]]*[0-9a-f]*' "$probe" "$out/log" 2>/dev/null | head -1 | grep -o '[0-9a-f]*$')
echo
echo "=== $t, its output (the testfail callbacks' dbgmsg and dmesg dumps shortened):"
sed 's/^[0-9:.]* //' "$merged" 2>/dev/null | awk '
	/Tailing last [0-9]+ lines of zfs_dbgmsg log/ { skip = 1; n = 0; print "    " $0; next }
	skip && /End of zfs_dbgmsg log/ { skip = 0; printf "    (%d lines of dbgmsg left out)\n", n; print "    " $0; next }
	skip { n++; next }
	{ print "    " $0 }'
echo
echo "=== leak check (-L zfs_hygiene.py) reports:"
grep -h 'Leaked state' "$out/log" 2>/dev/null | sed 's/^[0-9:.]* //; s/^/    /' | head -20
[ -s /run/zts/reasons ] && { echo "# log_fail reasons (each logged before its cleanup ran):"; sed 's/^/    /' /run/zts/reasons; }
r=$(grep -h "/$t " "$out/log" 2>/dev/null | grep -o '\[[A-Z]*\]$' | tail -1)
nsp=$(grep -c 'no such pool' "$merged" 2>/dev/null)
for i in 0 1 2; do losetup -d /dev/loop$i 2>/dev/null; done
cd /; umount "$FILEDIR" 2>/dev/null; kill "$WATCH" 2>/dev/null
[ -s /run/zts/oops ] && { sleep 3; exit 1; }
echo
echo "# summary: probe test shell SigIgn=${ign:-?} (bit 0x1000 = SIGPIPE ignored); $t ${r:-NONE}; \"no such pool\" lines: ${nsp:-0}"
case $r in
"[FAIL]")
	if [ "${nsp:-0}" -gt 0 ]; then
		echo "RESULT BUG: $t FAILED: its pool vanished mid-test (\"no such pool\"), destroyed by its own cleanup, which log_fail ran in the kstat | grep -q pipeline's subshell (tests run with SigIgn=$ign, $build build)"; exit 1
	fi
	echo "RESULT ERROR: $t failed some other way (no \"no such pool\"; $build build)"; exit 2 ;;
"[PASS]")
	echo "RESULT OK: $t PASSED through the default runner (-L), with dbgmsg growing (SigIgn=$ign, $build build)"; exit 0 ;;
esac
echo "RESULT ERROR: $t: unexpected result '${r:-none}' ($build build)"; exit 2
