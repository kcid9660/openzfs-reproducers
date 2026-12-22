#!/bin/bash
# demo.sh -- bug #439: writeback of dirty mmap pages livelocks on a suspended
# failmode=continue pool.
#
# Both images carry openzfs/zfs#19976 (not merged yet): the fix branch is
# master + #19976's two commits + this bug's test + its fix, and the break is
# the same branch without the fix (the test commit).  Without #19976, syncfs(2)
# and sync(2) on an already suspended pool block earlier, in
# zil_commit_itx_assign() (bug #275), and this demo would show that hang
# instead of the writeback livelock.
#
# With failmode=continue, a putpage on a suspended pool can't assign its tx
# and dirties the page again, to be written once the pool resumes.  Two
# things go wrong (Linux only):
#  - the page is taken off wbc->nr_to_write but not counted as skipped, so
#    a writeback that wrote nothing looks like progress to the flusher, and
#    background writeback retries it at once, for as long as the pool stays
#    suspended: the flush kworker spins at 100% CPU (every kernel, 6.8 too);
#  - zpl_writepages() leaves wbc->sync_mode at WB_SYNC_NONE when its ZIL
#    commit fails, so the kernel's sync livelock prevention never refreshes
#    the inode's dirtied_when, and the WB_SYNC_ALL work of sync(2)/syncfs(2)
#    gets the same inode back forever: they never return (kernels 6.18 and
#    newer, where ZFS's own write_cache_pages loop carries on past a failed
#    page; on older kernels the kernel's write_cache_pages stops at the first
#    error and sync returns).
#
#   1. a pool (failmode=continue) on one disk; a 4 MiB file, in the page cache
#   2. suspend it: writes and the vdev probe fail, a txg sync suspends the pool
#   3. store into every page of the file through a shared mapping (the pages
#      are cached, so this needs nothing from the pool); they stay dirty
#   4. background writeback: dirty_background_bytes 1 MiB (below the 4 MiB
#      dirty); sample the flush kworker ("+flush-zfs-N") 50 times over 5 s
#   5. syncfs(2), sync(2) and fsync(2), each given 20 s; sample again
#   repro (test commit): the kworker is running (R) in most samples and
#      burns CPU; on 6.18+ kernels syncfs and sync are still waiting after
#      20 s -> "RESULT BUG: writeback livelock on the suspended pool"
#   fixed (branch head): the kworker is idle, syncfs returns EIO, sync
#      returns, fsync returns EIO -> "RESULT OK: no writeback livelock"
#   6. zinject -c all; zpool clear: the pool resumes, anything still waiting
#      returns, the dirty pages are written
#   7. the file holds what was stored through the mapping, after an
#      export/import and a scrub too
# Pool demo439 on the run disk $DEMO_DISK, or a file in /var/tmp/demo439.
# Exported at the end.  About 90 s (130 s on the repro).
set -u
P=demo439 FS=demo439/fs D=/var/tmp/demo439 W=20
H=${SYNCOP_BIN:-/demo/syncop} MD=${MMAPDIRTY_BIN:-/demo/mmapdirty}
mkdir -p $D
V=${DEMO_DISK:-}
[ -n "$V" ] || { truncate -s 1G $D/vdev0; V=$D/vdev0; }
BGB=/proc/sys/vm/dirty_background_bytes BGR=/proc/sys/vm/dirty_background_ratio
sbgb=$(cat $BGB) sbgr=$(cat $BGR)

run() { echo "\$ $*"; "$@"; }
st() {	# [label]: the pool's state after a step
	echo "--- zpool status -v $P${1:+   ($1)}"
	zpool status -v $P 2>&1 | sed 's/^/    /'
}
state() { cat /proc/spl/kstat/zfs/$P/state 2>/dev/null; }
digest() { sha256sum "$1" | cut -c1-16; }
dirty() { awk '/^(Dirty|Writeback):/ { printf "%s %s kB  ", $1, $2 }' /proc/meminfo; echo; }
restore_bg() {	# writing one of the pair zeroes the other
	if [ "$sbgb" != 0 ]; then echo $sbgb >$BGB; else echo $sbgr >$BGR; fi
}
result() {	# the RESULT line, also through the kernel's console
	echo N >/sys/module/printk/parameters/time 2>/dev/null
	echo "<2>$1" >/dev/kmsg 2>/dev/null
	echo; echo "$1"
}
# kworker CPU time in clock ticks (utime + stime of every kworker)
kw_ticks() {
	local f l t=0 a
	for f in /proc/[0-9]*/stat; do
		read -r l <"$f" 2>/dev/null || continue
		case $l in *"(kworker/"*) ;; *) continue ;; esac
		read -ra a <<<"${l##*) }"
		t=$((t + a[11] + a[12]))
	done
	echo $t
}
# flusher LABEL: sample, every 0.1 s for 5 s, whether a kworker doing
# writeback for a ZFS dataset is running (state R).  A kworker's name shows
# the bdi it's flushing while it works on it ("kworker/u8:1+flush-zfs-3"),
# and this demo's dataset is the only one with dirty pages.  Sets busy.
flusher() {
	local n f l s seen= c0 c1
	busy=0; c0=$(kw_ticks)
	for n in $(seq 50); do
		for f in /proc/[0-9]*/stat; do
			read -r l <"$f" 2>/dev/null || continue
			case $l in *"+flush-zfs-"*) ;; *) continue ;; esac
			s=${l##*) }; s=${s%% *}
			[ -n "$seen" ] || seen="${l#*(}"
			[ "$s" = R ] && { busy=$((busy + 1)); seen="${l#*(}"; break; }
		done
		sleep 0.1
	done
	c1=$(kw_ticks)
	seen=${seen%%) *}
	echo "  $1: ZFS flush kworker running (R) in $busy of 50 samples over 5 s${seen:+ ($seen)}"
	echo "  $1: all kworkers used $(awk -v t=$((c1 - c0)) 'BEGIN { printf "%.2f", t / 100 }') s of CPU in that time"
	echo "  $1: $(dirty)"
}
# bounded NAME CMD...: start CMD in the background; report whether it
# returned within $W s.  Sets <NAME>_pid (still running) or <NAME>_rc.
bounded() {
	local n=$1 i pid; shift
	echo "\$ $*    (in the background, given $W s)"
	"$@" >$D/$n.out 2>&1 &
	pid=$!
	for i in $(seq $((W * 5))); do kill -0 $pid 2>/dev/null || break; sleep 0.2; done
	if kill -0 $pid 2>/dev/null; then
		echo "  $n: STILL WAITING after $W s (process state $(awk '{ print $3 }' /proc/$pid/stat))"
		if [ -s /proc/$pid/stack ]; then
			echo "  its kernel stack:"; sed 's/^/    /' /proc/$pid/stack | head -14
		else
			echo "  waiting in $(cat /proc/$pid/wchan 2>/dev/null)"
		fi
		eval "${n}_pid=$pid ${n}_rc="
	else
		wait $pid; local rc=$?
		sed 's/^/  /' $D/$n.out
		eval "${n}_pid= ${n}_rc=$rc"
	fi
}

echo "# $(uname -sr); build ${DEMO_BUILD:-?}: $(cat /sys/module/zfs/version)"
echo "# both builds include openzfs/zfs#19976 (sync on an already suspended pool returns)"
echo "# vdev: $V"
zinject -c all >/dev/null 2>&1
zpool destroy -f $P 2>/dev/null
zpool labelclear -f "$V" 2>/dev/null
mkdir -p /etc/zfs
SZ=$((4 * 1024 * 1024))
$MD fill $D/expected $SZ 0xa5 || { result "RESULT ERROR: mmapdirty fill failed"; exit 2; }
dd if=/dev/urandom of=$D/fillsrc bs=128k count=8 status=none

echo; echo "## 1. a pool (failmode=continue) and a 4 MiB file, read into the page cache"
run zpool create -f -o failmode=continue -O compression=off $P "$V" ||
    { result "RESULT ERROR: zpool create failed"; exit 2; }
run zfs create $FS
M=/$FS
run dd if=/dev/urandom of=$M/file bs=1M count=4 status=none
run zpool sync $P
run cat $M/file >/dev/null
echo "  file sha256 $(digest $M/file) (random data); failmode=$(zpool get -H -o value failmode $P)"
st "created, file written"

echo; echo "## 2. suspend the pool: writes and the vdev probe fail, a txg sync"
run zinject -d "$V" -e io -T write $P
run zinject -d "$V" -e nxio -T probe $P
echo "\$ dd if=fillsrc of=$M/fill bs=128k count=8    (dirty data for the next txg)"
dd if=$D/fillsrc of=$M/fill bs=128k count=8 status=none
echo "\$ zpool sync $P &    (the txg sync fails and suspends the pool)"
zpool sync $P &
zs=$!
for _ in $(seq 150); do [ "$(state)" = SUSPENDED ] && break; sleep 0.2; done
echo "  pool state (kstat): $(state)"
if [ "$(state)" != SUSPENDED ]; then
	zinject -c all >/dev/null; zpool clear $P; wait
	result "RESULT ERROR: the pool did not suspend"; exit 2
fi
st "suspended"

echo; echo "## 3. store 0xa5 into every page of the file through a shared mapping"
run $MD dirty $M/file 0xa5 || { zinject -c all; zpool clear $P; result "RESULT ERROR: mmapdirty failed"; exit 2; }
echo "  $(dirty)"
st "pages dirty, pool suspended"

echo; echo "## 4. background writeback (threshold below the dirty data)"
echo "\$ echo 1048576 > $BGB    (was bytes=$sbgb ratio=$sbgr)"
echo 1048576 >$BGB
echo "\$ sleep 6    (the flusher's periodic wakeup is every 5 s)"
sleep 6
flusher background
bg_busy=$busy
restore_bg
echo "  restored the background threshold"
st "after background writeback"

echo; echo "## 5. sync ops on the suspended pool"
bounded syncfs $H syncfs $M
bounded sync $H sync
bounded fsync $H fsync $M/file
flusher "after the sync ops"
after_busy=$busy
st "after the sync ops (pool still suspended)"
blocked=
for n in syncfs sync fsync; do
	eval "pid=\$${n}_pid"; [ -n "$pid" ] && blocked="${blocked:+$blocked, }$n"
done
fs_err=$(grep -o -- '-1 [A-Z]*' $D/syncfs.out 2>/dev/null | cut -d' ' -f2)
f_err=$(grep -o -- '-1 [A-Z]*' $D/fsync.out 2>/dev/null | cut -d' ' -f2)

echo; echo "## 6. resume the pool"
run zinject -c all
run zpool clear $P
for n in syncfs sync fsync; do
	eval "pid=\$${n}_pid"
	[ -n "$pid" ] || continue
	wait $pid; eval "${n}_rc=$?"
	echo "  $n: finished after the clear:"; sed 's/^/    /' $D/$n.out
done
wait $zs; echo "  zpool sync: finished (exit $?)"
run sync
echo "  $(dirty)"
st "after zpool clear"

echo; echo "## 7. the data"
fail=
echo "  file sha256 $(digest $M/file) (stored through the mapping: $(digest $D/expected))"
cmp -s $D/expected $M/file || fail+="file differs; "
cmp -s $D/fillsrc $M/fill || fail+="fill differs; "
run zpool export $P || fail+="export failed; "
run zpool import -d "$(dirname "$V")" $P || { result "RESULT ERROR: import failed"; exit 2; }
echo "  after the import: file sha256 $(digest $M/file), fill sha256 $(digest $M/fill) (written: $(digest $D/fillsrc))"
run cmp $D/expected $M/file || fail+="file differs after the import; "
run cmp $D/fillsrc $M/fill || fail+="fill differs after the import; "
run zpool scrub -w $P || fail+="scrub failed; "
st "the final state"
s=$(zpool status -v $P)
echo "$s" | awk -v p=$P '$1 == p { print $2; exit }' | grep -qx ONLINE || fail+="pool not ONLINE; "
echo "$s" | grep -q 'errors: No known data errors' || fail+="data errors; "
run zpool export $P
[ -z "$fail" ] && echo "  data intact: the file holds the stored 0xa5 pattern, fill matches" ||
    echo "  DATA PROBLEMS: ${fail%; }"

spin=
[ $bg_busy -ge 25 ] && spin="background flush kworker spinning ($bg_busy/50 samples)"
[ $after_busy -ge 25 ] && spin="${spin:+$spin, }flush kworker spinning after the sync ops ($after_busy/50)"
if [ -n "$blocked" ] || [ -n "$spin" ]; then
	result "RESULT BUG: writeback livelock on the suspended pool: ${blocked:+$blocked still waiting after $W s (returned only after zpool clear)${spin:+; }}$spin${fail:+ (and: ${fail%; })}"
	exit 1
fi
if [ -n "$fail" ]; then
	result "RESULT ERROR: no livelock, but: ${fail%; }"
	exit 2
fi
if [ "$fs_err" = EIO ] && [ "$f_err" = EIO ]; then
	result "RESULT OK: no writeback livelock: flush kworker idle ($bg_busy/50, $after_busy/50 samples), syncfs EIO, sync returned, fsync EIO; after zpool clear the data is intact"
	exit 0
fi
result "RESULT ERROR: no livelock, but syncfs returned ${fs_err:-0} and fsync ${f_err:-0}, not EIO, on the suspended pool"
exit 2
