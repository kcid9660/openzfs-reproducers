#!/bin/bash
# demo.sh -- wrouesnel/fix-zil-sync-open-order (Linux), openzfs/zfs#20260.
# A write made while another thread first opens the file O_SYNC is lost
# after a crash: replay applies an older truncate after it.  Follows the
# branch's ZTS test slog/slog_replay_fs_sync_open, with its one-shot
# test-only delays (each resets itself to 0 when it fires):
#   zil_async_to_sync_delay_ms  holds the open between raising z_sync_cnt
#                               and moving the file's pending records
#   zil_itx_assign_delay_ms     holds a logger between reading z_sync_cnt
#                               and assigning its record
#
#  1. A pool with a slog (two files), two 64K files a and b, freeze.
#  2. Case A (order 1): truncate a to 0 and back to 64K (pending, async).
#     Its first O_SYNC open is held inside the delay with the count already
#     raised; meanwhile 4K is written to a (the record goes on the sync
#     list, ahead of the truncate the open then moves behind it).
#  3. Case B (order 2): truncate b to 0, its record held before assignment
#     with a count of 0 read; meanwhile b is opened O_SYNC (nothing to move);
#     then the truncate's record is assigned to the async list, and 4K is
#     written to b (sync).  fsync later moves the truncate behind the write.
#  4. fsync both files, copy the two pool files as a crash would leave
#     them, and import the copies: the log is replayed.
#
# RESULT BUG: replay undid an fsynced write (a: its first 4K are zeros;
#   b: empty).
# RESULT OK: both files hold their fsynced 4K after replay.
set -u
. /etc/demo-env 2>/dev/null
P=sop M=/var/tmp/sop
FS=$P/fs A=/$P/fs/a B=/$P/fs/b
T=/sys/module/zfs/parameters
DELAY=4000
x() { echo "# $*"; "$@" 2>&1; }
say() { echo; echo "=== $*"; }
status() { echo "# zpool status -v $P"; zpool status -v $P 2>&1 | sed 's/^/    /'; }
hex16() { od -An -tx1 -N16 "$1" | tr -s ' ' | sed 's/^ //'; }
show() {	# FILE: size and first 16 bytes
	echo "    $1: $(stat -c %s "$1") bytes, first 16 bytes: $(hex16 "$1")"
}
wait_fired() {	# TUNABLE: wait for the one-shot delay to fire (it resets to 0)
	local i
	for ((i = 0; i < 200; i++)); do
		[ "$(cat $T/$1)" = 0 ] && return 0
		sleep 0.05
	done
	return 1
}
# sync_open FILE FIFO: open FILE O_WRONLY|O_SYNC (GNU dd oflag=sync) and
# hold it open until the FIFO's writer closes; sets SOPID to dd's pid.  dd
# opens the FIFO first, then FILE.
sync_open() {
	rm -f "$2"; mkfifo "$2"
	dd if="$2" of="$1" oflag=sync conv=notrunc status=none &
	SOPID=$!
}
opened() { [ "$(readlink /proc/$1/fd/1 2>/dev/null)" = "$2" ]; }	# PID FILE
wait_opened() {	# PID FILE SECS
	local i
	for ((i = 0; i < $3 * 20; i++)); do
		opened "$1" "$2" && return 0
		sleep 0.05
	done
	return 1
}

echo "=== A write made during a file's first O_SYNC open, then replay ($DEMO_BUILD build)"
echo "    image build: $(head -1 /etc/zfshunt-build), kernel $(uname -r)"
[ -f $T/zil_async_to_sync_delay_ms ] && [ -f $T/zil_itx_assign_delay_ms ] ||
    { echo "RESULT ERROR: this build has no zil_*_delay_ms test tunables"; exit 2; }
zpool export $P 2>/dev/null
umount $M 2>/dev/null; mkdir -p $M
mke2fs -q -F -b 4096 "$DEMO_DISK" >/dev/null 2>&1 && mount -t ext4 "$DEMO_DISK" $M ||
    { echo "RESULT ERROR: no file system on $DEMO_DISK"; exit 2; }
mkdir -p $M/copy
dd if=/dev/zero of=$M/data bs=1M count=0 seek=256 status=none
dd if=/dev/zero of=$M/slog bs=1M count=0 seek=64 status=none
dd if=/dev/urandom of=$M/new bs=4k count=1 status=none

say "1. A pool with a slog, two 64K files, then freeze the pool"
x zpool create -f -o cachefile=none $P $M/data log $M/slog ||
    { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs create -o compression=off $FS
x dd if=/dev/urandom of=$A bs=64k count=1 status=none
x dd if=/dev/urandom of=$B bs=64k count=1 status=none
# start the file system's log (its header needs a txg sync) before freezing
dd if=/dev/zero of=/$FS/sync bs=1 count=1 conv=fsync status=none
x zpool sync $P
x zpool freeze $P
status
echo "# the 4K each file is about to get (written, then fsynced):"
echo "    new: first 16 bytes: $(hex16 $M/new)"

say "2. Case A: a write while the first O_SYNC open is between raising the count and moving the records"
x truncate -s 0 $A
x truncate -s 64k $A
exec 5<>$A
echo "# echo $DELAY > zil_async_to_sync_delay_ms; open $A O_SYNC (dd oflag=sync)"
echo $DELAY > $T/zil_async_to_sync_delay_ms
sync_open $A $M/fifo.a; opa=$SOPID
exec 6>$M/fifo.a
wait_fired zil_async_to_sync_delay_ms || { echo "RESULT ERROR: case A: the open never reached the delay"; exit 2; }
opened $opa $A && { echo "RESULT ERROR: case A: the open returned without waiting"; exit 2; }
echo "# the open is inside the delay (count raised, records not moved yet); write 4K at offset 0:"
echo "# dd if=$M/new bs=4k count=1 >&5   (fd 5: $A, opened before)"
dd if=$M/new bs=4k count=1 status=none >&5 || { echo "RESULT ERROR: case A: the write failed"; exit 2; }
exec 5>&-
wait_opened $opa $A 30 || { echo "RESULT ERROR: case A: the open did not return"; exit 2; }
echo "# the O_SYNC open has returned"
x dd if=/dev/null of=$A conv=notrunc,fsync status=none
exec 6>&-; wait $opa

say "3. Case B: a truncate that read a count of 0 is assigned after the first O_SYNC open"
echo "# echo $DELAY > zil_itx_assign_delay_ms; truncate -s 0 $B (in the background)"
echo $DELAY > $T/zil_itx_assign_delay_ms
truncate -s 0 $B &
tpid=$!
wait_fired zil_itx_assign_delay_ms || { echo "RESULT ERROR: case B: the truncate never reached the delay"; exit 2; }
kill -0 $tpid 2>/dev/null || { echo "RESULT ERROR: case B: the truncate did not wait"; exit 2; }
echo "# the truncate's record is inside the delay; open $B O_SYNC (dd oflag=sync)"
sync_open $B $M/fifo.b; opb=$SOPID
exec 7>$M/fifo.b
wait_opened $opb $B 30 || { echo "RESULT ERROR: case B: the open did not return"; exit 2; }
if kill -0 $tpid 2>/dev/null; then
	echo "# the O_SYNC open returned while the truncate's record was still waiting"
else
	echo "# the O_SYNC open waited for the truncate"
fi
wait $tpid
echo "# the truncate has returned; write 4K at offset 0 and fsync:"
x dd if=$M/new of=$B bs=4k count=1 conv=notrunc status=none
x dd if=/dev/null of=$B conv=notrunc,fsync status=none
exec 7>&-; wait $opb

say "4. A crash: copy the pool files as they are now, then replay the copies"
echo "# before the crash, both files hold the fsynced 4K:"
show $A; show $B
status
x cp $M/data $M/slog $M/copy/
echo "# the log in the copies, in replay order (zdb -e -p $M/copy -ivvv $FS);"
echo "# a is object $(stat -c %i $A), b is object $(stat -c %i $B):"
zdb -e -p $M/copy -ivvv $FS 2>&1 | grep -A1 -E 'TX_(WRITE|TRUNCATE|SETATTR) +len' | grep -v '^--' | sed 's/^/    /'
x zpool export $P
x zpool import -d $M/copy $P || { echo "RESULT ERROR: import of the copies failed"; exit 2; }
status

say "5. After replay"
cp $M/new $M/expect.a; truncate -s 64k $M/expect.a
cp $M/new $M/expect.b
echo "# expected: a = the 4K, then 60K of zeros (65536 bytes); b = the 4K (4096 bytes)"
echo "    new: first 16 bytes: $(hex16 $M/new)"
lost=
for f in a b; do
	show /$FS/$f
	if cmp -s /$FS/$f $M/expect.$f; then
		echo "    -> $f: the fsynced write is KEPT"
	else
		echo "    -> $f: the fsynced write is LOST"
		lost="$lost $f"
	fi
done
x zpool export $P

echo
if [ -z "$lost" ]; then
	echo "RESULT OK: both fsynced writes survived replay (a: order 1, b: order 2)"
else
	echo "RESULT BUG: replay undid the fsynced write of:$lost (an older truncate was replayed after it)"
fi
