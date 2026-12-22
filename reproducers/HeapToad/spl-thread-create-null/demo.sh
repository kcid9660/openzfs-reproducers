#!/bin/bash
# demo.sh -- PR openzfs/zfs#20336 (@HeapToad): __thread_create() checks
# spl_kthread_create() with IS_ERR(), but spl_kthread_create() returns NULL
# on failure, so a failed kernel thread creation went on to
# wake_up_process(NULL).
#
# kthread_create() fails with -EAGAIN when the system is at
# kernel.threads-max.  The demo:
#   1. pool trimp on a file vdev; a subshell, forked now, waits on a FIFO and
#      then execs "zpool trim trimp" (exec: no fork needed later);
#   2. kernel.threads-max = 20 (the minimum: every fork and kernel thread
#      creation fails), release the subshell, wait 3 s (bash builtins only),
#      restore threads-max;
#   3. kernel log, zpool status -v, then cancel the trim, export and import.
#
#   master (bug): "BUG: kernel NULL pointer dereference" in
#     wake_up_process() from __thread_create() <- vdev_trim() -> "RESULT BUG"
#   PR (fix):     thread_create() returns NULL, no kernel report; the step 3
#     output shows what the caller then does with the missing thread
#     -> "RESULT OK"
#
# Run as root:  /demo/demo.sh      about 30 s.
set -u
P=trimp W=/var/tmp/trimp TM=/proc/sys/kernel/threads-max
step() { echo; echo "### $*"; }
run() { echo "# $*"; "$@"; }
st() { echo "# zpool status -v $P"; zpool status -v $P 2>&1 | sed 's/^/  /'; }
pause() { read -r -t "$1" <> $W/nap || true; }	# a sleep with no fork
mkdir -p $W; rm -f $W/fifo $W/nap $W/vdev; mkfifo $W/fifo $W/nap
echo "kernel $(uname -r); zfs $(cat /sys/module/zfs/version); build: $DEMO_BUILD"

step "1. pool $P on a file vdev; a subshell waits to exec zpool trim"
truncate -s 1G $W/vdev
run zpool create -f -o cachefile=none $P $W/vdev || { echo "RESULT ERROR: zpool create"; exit 2; }
dd if=/dev/urandom of=/$P/f bs=1M count=64 status=none; rm /$P/f; zpool sync $P
st
( read -r x < $W/fifo; exec zpool trim $P ) > $W/trim.out 2>&1 &
TPID=$!
K=$(dmesg | wc -l)

step "2. kernel.threads-max = 20, start the trim, wait 3 s, restore"
OLD=$(cat $TM)
echo "# nr_threads now: $(cut -d' ' -f4 /proc/loadavg | cut -d/ -f2); threads-max $OLD"
echo 20 > $TM
echo go > $W/fifo
pause 3
echo $OLD > $TM
echo "# threads-max restored to $(cat $TM)"
pause 2
if kill -0 $TPID 2>/dev/null; then echo "zpool trim (pid $TPID) still running"; else wait $TPID; echo "zpool trim exited rc=$?: $(cat $W/trim.out)"; fi

step "3. kernel log since the trim; pool state"
k=$(dmesg | sed -n "$((K + 1)),\$p" | grep -aE 'BUG:|Oops|RIP:|wake_up_process|__thread_create|vdev_trim|VERIFY|PANIC|Call Trace' | head -12)
if [ -n "$k" ]; then
	echo "$k" | sed 's/^/  /'
	echo "# zpool status -v $P (in the background: it may block on locks the dead thread held)"
	zpool status -v $P > $W/status.out 2>&1 & sp=$!
	for ((i = 0; i < 50; i++)); do kill -0 $sp 2>/dev/null || break; pause 0.2; done
	if kill -0 $sp 2>/dev/null; then
		echo "  zpool status has not returned after 10 s: $(grep -E '^State:' /proc/$sp/status 2>/dev/null)"
	else
		sed 's/^/  /' $W/status.out
	fi
	echo "RESULT BUG: kernel report after the failed kernel thread creation"
	exit 1
fi
echo "  (nothing)"
st
echo "# kernel threads named vdev_trim: $(cat /proc/[0-9]*/comm 2>/dev/null | grep -c '^vdev_trim')"
run zpool trim -c $P
st
run zpool export $P && run zpool import -d $W $P
st
echo "RESULT OK: thread creation failed without a kernel report (see the trim state above)"
