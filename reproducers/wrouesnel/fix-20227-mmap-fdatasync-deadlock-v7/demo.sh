#!/bin/bash
# demo.sh -- wrouesnel/fix-20227-mmap-fdatasync-deadlock-v7 (openzfs/zfs#20227)
#
# An unprivileged user (uid 1000) runs four threads on a one-page file that
# is mapped MAP_SHARED: S stores into the page through the mapping, C and F
# call fdatasync(), P pwrite()s the page's own bytes back over it.
#
# The cycle: P holds the range lock (writer) and an assigned tx in
# zfs_write() and waits for the page lock in update_pages(); F waits for the
# page's syncing writeback with the page locked; C's zil_commit(), which
# ends that writeback, waits for the range lock in zfs_get_data(). The tx
# keeps the txg from quiescing, so every writer on the pool hangs.
#
# Three runs of 30 s, as the branch's ZTS test mmap/mmap_fdatasync_pwrite:
#   1. F = fdatasync()       - deadlocks on Linux 6.18+ (our own writeback loop)
#   2. F = sync_file_range(WAIT_BEFORE|WRITE|WAIT_AFTER) - WB_SYNC_ALL (5.2+)
#   3. F = syncfs()          - WB_SYNC_ALL on every kernel
# If the threads stop making progress for 15 s (or the helper hasn't exited
# 45 s after it should have), the demo prints their kernel stacks, the
# pool's txg states and whether `zpool sync` returns, then RESULT BUG. The
# pool is left wedged; the runtime powers the VM off.
set -u
. /etc/demo-env 2>/dev/null
P=mmrepro SECS=30
x() { echo "# $*"; "$@"; }
txgs() { echo "# /proc/spl/kstat/zfs/$P/txgs (tail)"; tail -n 4 /proc/spl/kstat/zfs/$P/txgs | sed 's/^/    /'; }

echo "=== #20227: pwrite + MAP_SHARED stores + syncs on one file ($DEMO_BUILD build)"
echo "    kernel $(uname -r)"
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none -O mountpoint=/run/$P -O recordsize=128K \
    -O compression=lz4 -O atime=off -O xattr=sa $P $DEMO_DISK ||
    { echo "RESULT ERROR: zpool create failed"; exit 2; }
mkdir -p /run/$P/t && chown 1000:1000 /run/$P/t && chmod 755 /run/$P /run/$P/t
echo "# /run/$P/t belongs to uid 1000; the workload runs as uid 1000"
echo 1 >/proc/sys/kernel/sysrq 2>/dev/null

run() {	# LABEL HELPER-FLAGS
	local label=$1 flags=$2 log=/run/mfp-$1.log pid t last= same=0 now
	echo; echo "=============== run: F = $label, $SECS s ==============="
	echo "# /demo/mfp -u 1000 $flags /run/$P/t/file $SECS"
	/demo/mfp -u 1000 $flags /run/$P/t/file $SECS >$log 2>&1 &
	pid=$!
	t=0
	while kill -0 $pid 2>/dev/null; do
		sleep 1; t=$((t + 1))
		now=$(tail -n 1 $log | sed -n 's/.* C=/C=/p')
		if [ -n "$now" ] && [ "$now" = "$last" ]; then same=$((same + 1)); else same=0; fi
		last=$now
		[ $((t % 10)) = 0 ] && echo "    ${t}s: $(tail -n 1 $log)"
		if [ $same -ge 15 ] || [ $t -ge $((SECS + 45)) ]; then
			echo "# no progress: C/F/P counters unchanged for $same s ($(tail -n 1 $log))"
			echo "# kernel stacks of the workload's threads:"
			for k in /proc/$pid/task/*; do
				echo "  -- tid ${k##*/} state $(awk '{print $3}' $k/stat)"
				sed 's/^/     /' $k/stack 2>/dev/null
			done
			txgs
			echo "# zpool sync $P (give it 20 s):"
			( zpool sync $P; echo "    zpool sync returned $?" ) &
			local sp=$!
			sleep 20
			kill -0 $sp 2>/dev/null && echo "    zpool sync $P is still blocked after 20 s"
			txgs
			echo "RESULT BUG: $label run deadlocked (pwrite, mapped stores and syncs on one file); the pool's txgs are stuck"
			exit 1
		fi
	done
	wait $pid; rc=$?
	echo "    end: $(tail -n 1 $log) (exit $rc)"
	[ $rc = 0 ] || { cat $log; echo "RESULT ERROR: helper failed (exit $rc)"; exit 2; }
	x zpool sync $P || { echo "RESULT ERROR: zpool sync failed"; exit 2; }
}

run fdatasync ''
run sync_file_range -r
run syncfs -s
txgs
x zpool export $P
echo "RESULT OK: no deadlock in three runs (fdatasync, sync_file_range, syncfs); every thread made progress and the pool synced"
