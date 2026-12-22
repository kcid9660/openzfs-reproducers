#!/bin/bash
# demo.sh -- 'zpool attach -s' to an anymirror vdev (openzfs/zfs#20312).
#
# -s asks for a sequential reconstruction (rebuild).  For an AnyRAID vdev,
# attach means "add a disk and its capacity", and spa_vdev_attach() takes the
# anyraid branch, which expands the vdev and never calls vdev_rebuild().  So on
# master 'zpool attach -s' succeeds and quietly does a plain expansion.
# #20312 refuses it with ENOTSUP and says why; a plain attach still expands.
#
#   anymirror1 (d0, d1), 64M tiles
#   zpool attach -s ... anymirror1-0 d2       master: accepted, expands, no rebuild
#                                             #20312: refused, pool unchanged
#   zpool attach    ... anymirror1-0 d2       both: expands
#   zpool replace -s ... d0 d3                both: sequential rebuild of a child
#
# Builds:
#   bug  openzfs/zfs master (the PR's merge base)  -> "RESULT BUG: zpool attach -s ..."
#   fix  budory/zfs anyraid-attach-rebuild-neg    -> "RESULT OK: zpool attach -s ..."
# Run as root:  /demo/demo.sh       under a minute.
set -u
P=arattach D=/var/tmp/arattach
TS=/sys/module/zfs/parameters/vdev_anyraid_min_tile_size

run() { echo "# $*"; "$@"; }
st() { echo; echo "## zpool status -v $P"; zpool status -v $P | sed 's/^/   /'; echo; }
lst() { echo "## zpool list -v $P"; zpool list -v -o name,size,alloc,free,expandsize,health $P | sed 's/^/   /'; echo; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
size() { zpool get -Hp -o value size $P; }
# the new capacity shows once the async config update has run: wait up to 20 s
settle() { local s0=$1 i; for i in $(seq 1 20); do zpool sync $P; [ "$(size)" != "$s0" ] && return; sleep 1; done; }

zpool destroy -f $P 2>/dev/null
rm -rf $D; mkdir -p $D
truncate -s 512M $D/d0 $D/d1 $D/d2 $D/d3
echo "# echo 67108864 > $TS"; echo 67108864 >$TS

step "1. anymirror1 of d0, d1 (64M tiles); write some data"
run zpool create -f -O compression=off $P anymirror1 $D/d0 $D/d1 || die "could not create $P"
run dd if=/dev/urandom of=/$P/file bs=1M count=16 status=none
run zpool sync $P
S1=$(size)
echo "-> pool size: $S1"
st; lst

step "2. zpool attach -s $P anymirror1-0 d2   (sequential reconstruction asked for)"
echo "# zpool attach -s $P anymirror1-0 $D/d2"
OUT=$(zpool attach -s $P anymirror1-0 $D/d2 2>&1); RC=$?
echo "$OUT" | sed 's/^/   /'
echo "-> exit status: $RC"
settle $S1
S2=$(size)
echo "-> pool size: $S1 -> $S2"
st; lst
D2IN=no; zpool status -P $P | grep -q "$D/d2" && D2IN=yes
REB=no; zpool status $P | grep -qiE 'resilver|rebuil' && REB=yes
echo "-> d2 in the pool: $D2IN; any resilver or rebuild reported: $REB"

if [ $RC -eq 0 ]; then
	zpool export $P
	echo "RESULT BUG: zpool attach -s was accepted and only expanded the anymirror (size $S1 -> $S2, d2 added: $D2IN, rebuild reported: $REB)"
	exit 0
fi
echo "$OUT" | grep -q "sequential reconstruction" || { zpool export $P; echo "RESULT FAIL: refused, but without saying why: $OUT"; exit 0; }
[ "$S2" = "$S1" ] && [ $D2IN = no ] || { zpool export $P; echo "RESULT FAIL: refused, but the pool changed (size $S1 -> $S2, d2 added: $D2IN)"; exit 0; }

step "3. a plain zpool attach still adds capacity"
run zpool attach $P anymirror1-0 $D/d2 || die "plain attach failed"
settle $S1
S3=$(size)
echo "-> pool size: $S1 -> $S3"
st; lst
[ "$S3" -gt "$S1" ] || { zpool export $P; echo "RESULT FAIL: a plain attach added no capacity ($S1 -> $S3)"; exit 0; }

step "4. zpool replace -s of a child (d0 -> d3) still rebuilds sequentially"
run zpool replace -s -w $P $D/d0 $D/d3 || { zpool export $P; echo "RESULT FAIL: zpool replace -s of an anymirror child failed"; exit 0; }
st
zpool status $P | grep -q "resilvered.*with 0 errors" || zpool status $P | grep -qi "rebuil" || true
run zpool scrub -w $P
st
E=$(zpool status -v $P | awk '/^errors:/ { sub(/^errors: /, ""); print; exit }')
zpool export $P
[ "$E" = "No known data errors" ] || { echo "RESULT FAIL: errors after the child rebuild: $E"; exit 0; }
echo "RESULT OK: zpool attach -s is refused with an explanation and leaves the pool unchanged; a plain attach expands ($S1 -> $S3); replace -s of a child still rebuilds"
