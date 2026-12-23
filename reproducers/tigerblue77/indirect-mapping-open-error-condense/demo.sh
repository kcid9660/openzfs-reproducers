#!/bin/bash
# demo.sh -- companion of openzfs/zfs#19608: a pool that was exported while the
# mapping of a removed vdev was being condensed resumes the condense at the
# next writable import.  The condense thread reads the obsolete space map with
# VERIFY0, after the load has succeeded, so an unreadable space map still
# panics FreeBSD and hangs the pool on Linux with #19608 applied.
#
# Build: the head of #19608 (there is no fixed build)
#        -> readonly=on: imports, the file is intact
#        -> writable: the import returns, the condense thread fails a VERIFY,
#           and the pool can't be exported any more
#        -> "RESULT BUG: VERIFY failed in the condense thread ..."
# Run as root:  /demo/demo.sh       about a minute.
set -u
. "$(dirname "$0")/lib.sh"
PRM=/sys/module/zfs/parameters
zpool destroy -f C 2>/dev/null
rm -rf $D; mkdir -p $D/C $D/old
param() { echo "# echo $2 > $PRM/$1"; echo $2 >$PRM/$1; }

step "1. pool C: write a file, remove its vdev, copying in 32K segments"
truncate -s 256M $D/old/C $D/C/new
run zpool create -f -O compression=off -O mountpoint=/C C $D/old/C || die "create"
run dd if=/dev/urandom of=/C/keep bs=1M count=8 status=none
run dd if=/dev/urandom of=/C/rewritten bs=128k count=64 status=none
run zpool sync C
param zfs_remove_max_segment 32768
run zpool add -f C $D/C/new || die "add"
run zpool remove -w C $D/old/C || die "remove"
SUM=$(sum /C/keep); echo "-> sha256 of /C/keep: $SUM"

step "2. start a condense of the mapping, slowed down, and export during it"
param zfs_condense_indirect_commit_entry_delay_ms 1000
param zfs_condense_min_mapping_bytes 1
param zfs_condense_indirect_obsolete_pct 1
run dd if=/dev/urandom of=/C/rewritten bs=128k count=48 conv=notrunc status=none
run zpool sync C
for i in $(seq 10); do grep -q 'starting condense of vdev 0 from' /proc/spl/kstat/zfs/dbgmsg && break; zpool sync C; sleep 1; done
sleep 3
st C
run zpool export C || die "export"
grep -E 'condense of vdev' /proc/spl/kstat/zfs/dbgmsg | sed 's/^/   dbgmsg: /'
rm -f $D/old/C
param zfs_condense_indirect_commit_entry_delay_ms 0

step "3. overwrite every copy of the condense's obsolete space map"
zdb -e -p $D/C -dddd C 1 2>/dev/null | grep condensing_indirect
# spa_condensing_indirect_phys_t: vdev, obsolete space map object, new mapping object
o=$(zdb -e -p $D/C -dddd C 1 2>/dev/null | awk '/condensing_indirect/ { print $4; exit }')
[ -n "$o" ] || die "the exported pool has no unfinished condense"
echo "-> the obsolete space map is MOS object $o"
zdb -e -p $D/C -dddddd C $o 2>/dev/null | grep -E '^ *[0-9a-f]+ +L[0-9]' >$D/blk
cut -c1-110 $D/blk
[ "$(dvas <$D/blk | wc -l)" -ge 2 ] || die "expected at least 2 copies"
dvas <$D/blk | smash $D/C/new

step "4. import read-only: the condense isn't resumed"
try $D/C -o readonly=on C
[ $HUNG = 0 ] && [ $RC = 0 ] && [ $NEWV = 0 ] || die "the read-only import failed"
S=$(sum /C/keep); echo "-> sha256 of /C/keep: $S"; echo "   expected:            $SUM"
st C
run zpool export C || die "export"

step "5. import writable: the condense resumes"
try $D/C C
sleep 3
V=$(verifies)
dmesg | grep -E 'VERIFY.*failed|PANIC at' | tail -2 | sed 's/^/   kernel: /'
for p in $(ps -o pid,comm | awk '$2 ~ /^z_indirect_cond/ { print $1 }'); do
	echo "-> $(cat /proc/$p/comm): state $(awk '/^State/ { print $2 }' /proc/$p/status), stack:"
	grep -oE '(spl_panic|vdev_[a-z_]*|spa_[a-z_]*|space_map_[a-z_]*|zthr_[a-z_]*)' /proc/$p/stack | head -6 | sed 's/^/        /'
done
echo "# timeout 10 zpool status -v C"; timeout 10 zpool status -v C 2>&1 | sed 's/^/   /'

step "6. can the pool be exported?"
echo "# zpool export C"
zpool export C >$D/out 2>&1 & pid=$!
n=0; while kill -0 $pid 2>/dev/null && [ $n -lt 15 ]; do sleep 1; n=$((n + 1)); done
if kill -0 $pid 2>/dev/null; then ex="zpool export hangs"; echo "   -> still running after 15 s, state $(awk '/^State/ { print $2 }' /proc/$pid/status), stack:"
	grep -oE '(spa_[a-z_]*|zthr_[a-z_]*|zfs_ioc_[a-z_]*)' /proc/$pid/stack | head -6 | sed 's/^/        /'
else wait $pid; ex="zpool export exited $?"; sed 's/^/   /' $D/out; echo "   -> $ex"; fi
echo
if [ "$V" -gt 0 ]; then
	echo "RESULT BUG: VERIFY failed in the condense thread after a writable import; $ex. The same pool imports read-only with its file intact"
else
	echo "RESULT OK: no VERIFY failed while resuming the condense; $ex"
fi
