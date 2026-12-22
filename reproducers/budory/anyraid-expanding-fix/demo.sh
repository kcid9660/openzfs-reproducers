#!/bin/bash
# demo.sh -- after 'zpool attach' to an anymirror vdev, the vdev keeps
# growing although autoexpand is off (openzfs/zfs#20311).
#
# spa_vdev_attach() sets vdev_expanding on the AnyRAID top-level vdev so that
# its reopen adopts the attached disk's capacity, and never clears it.  Until
# the pool is exported, every later open of the vdev then adopts a larger
# size as if autoexpand were on: a child replaced by a bigger disk is taken in
# at the next reopen, EXPANDSZ never shows it, and the pool comes back bigger
# from the next import, with no 'zpool online -e'.  #20311 clears the flag
# right after the reopen.
#
#   anymirror1 (d0, d1: 512M), autoexpand=off, 64M tiles
#   zpool attach d2 (512M)              both: +1 tile of capacity (that's what attach is for)
#   zpool replace d0 -> d3 (1G); zpool reopen
#                                       master: no EXPANDSZ, grown on the next import
#                                       #20311: EXPANDSZ 128M, size kept until online -e
#
# Builds:
#   bug  openzfs/zfs master (the PR's merge base)  -> "RESULT BUG: ..."
#   fix  budory/zfs anyraid-expanding-fix          -> "RESULT OK: ..."
# Run as root:  /demo/demo.sh       under a minute.
set -u
P=arexpand D=/var/tmp/arexpand
TS=/sys/module/zfs/parameters/vdev_anyraid_min_tile_size

run() { echo "# $*"; "$@"; }
st() { echo; echo "## zpool status -v $P"; zpool status -v $P | sed 's/^/   /'; echo; }
lst() { echo "## zpool list -v $P"; zpool list -v -o name,size,alloc,free,expandsize,health $P | sed 's/^/   /'; echo; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
size() { zpool get -Hp -o value size $P; }
esize() { local e; e=$(zpool get -Hp -o value expandsize $P); [ "$e" = - ] && e=0; echo $e; }
settle() { local s0=$1 i; for i in $(seq 1 20); do zpool sync $P; [ "$(size)" != "$s0" ] && return; sleep 1; done; }

zpool destroy -f $P 2>/dev/null
rm -rf $D; mkdir -p $D
truncate -s 512M $D/d0 $D/d1 $D/d2
truncate -s 1G $D/d3
echo "# echo 67108864 > $TS"; echo 67108864 >$TS

step "1. anymirror1 of d0, d1 (512M each), autoexpand=off"
run zpool create -f -o autoexpand=off -O compression=off $P anymirror1 $D/d0 $D/d1 || die "could not create $P"
run dd if=/dev/urandom of=/$P/file bs=1M count=16 status=none
run zpool sync $P
run zpool get autoexpand $P
S1=$(size); echo "-> pool size: $S1"
lst

step "2. zpool attach d2 (512M): an anymirror attach adds capacity"
run zpool attach $P anymirror1-0 $D/d2 || die "attach failed"
settle $S1
S2=$(size); echo "-> pool size: $S1 -> $S2"
lst
[ "$S2" -gt "$S1" ] || die "the attach added no capacity"

step "3. zpool replace d0 with d3, a bigger (1G) disk; autoexpand is still off"
run zpool replace -w $P $D/d0 $D/d3 || die "replace failed"
run zpool reopen $P
sleep 2
S3=$(size); E3=$(esize)
echo "-> pool size: $S3, pending expansion (EXPANDSZ): $E3"
st; lst

step "4. export and import"
run zpool export $P
run zpool import -d $D $P || die "import failed"
S4=$(size); E4=$(esize)
echo "-> pool size: $S2 -> $S4, pending expansion (EXPANDSZ): $E4"
st; lst

if [ "$S4" -gt "$S2" ]; then
	zpool export $P
	echo "RESULT BUG: with autoexpand=off the anymirror grew from $S2 to $S4 without zpool online -e (EXPANDSZ after reopen: $E3): the attach left it expanding"
	exit 0
fi
[ "$E4" -gt 0 ] || { zpool export $P; echo "RESULT FAIL: no growth, but no pending expansion either (EXPANDSZ $E4)"; exit 0; }

step "5. zpool online -e d3 takes in the pending expansion"
run zpool online -e $P $D/d3
settle $S4
S5=$(size)
echo "-> pool size: $S4 -> $S5"
lst
zpool export $P
[ "$S5" -gt "$S4" ] || { echo "RESULT FAIL: zpool online -e did not expand ($S4 -> $S5)"; exit 0; }
echo "RESULT OK: with autoexpand=off the anymirror kept its size ($S2) after the replace, reopen and import, with $E4 bytes pending in EXPANDSZ; zpool online -e expanded it to $S5"
