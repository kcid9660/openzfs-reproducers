#!/bin/bash
# demo.sh -- a sequential rebuild ("zpool attach -s" / "zpool replace -s")
# reads with no checksum, and on master it can copy stale data over the only
# good copy.  Two triggers, one part each:
#
# Part A (openzfs/zfs#19922): the old drive's reads fail.
#   Pool: data drive a + special drive s (metadata on s, so the pool stays
#   usable), 20 files of 1 MiB.  Every read of a fails (zinject) while b is
#   attached with "zpool attach -s" (the scrub that normally follows a rebuild
#   is turned off, to show the rebuild's own result).  Then the errors stop.
#   bug: the mirror fell back to b, which has no data yet, and wrote that back
#        over a; the rebuild reported no errors, and b looks complete, so
#        "zpool detach a" is accepted -> every file is damaged
#   fix: the rebuild reports the read errors and leaves b's DTL alone: a still
#        has every file, "zpool detach a" is refused until a scrub has copied
#        the data to b, then b alone holds every file
#
# Part B (openzfs/zfs#20247, @ahrens): the old drive fails writes.
#   Pool: old drive with a hot spare, file A (32 MiB).  With the rebuild
#   paused, "zpool replace -s" to the spare, then every write to the old drive
#   fails without reaching it (zinject -e io-prefail) while file B (32 MiB) is
#   written: B is only on the spare.  Then the rebuild and its scrub run, and
#   the pool is imported from the spare alone.
#   bug: the rebuild copied the old drive's stale blocks over B (and the pool
#        metadata written meanwhile) with no errors; the scrub can't repair
#        them -> A and B lost
#   fix: the rebuild refuses to read the old drive for those blocks (errors
#        counted), the scrub repairs the spare -> A and B intact
#
# Builds:
#   bug  fix-rebuild-unreadable-source-v2~4 (master + the first ZTS test)
#        -> "RESULT BUG: both rebuild cases destroyed data; ..."
#   fix  fix-rebuild-unreadable-source-v2 (the branch head)
#        -> "RESULT OK: both rebuild cases kept the data; ..."
# Run as root:  /demo/demo.sh       a minute or two.
set -u
P=demorb D=/var/tmp/demorb N=20
P2=demorw D2=/var/tmp/demorw
PARM=/sys/module/zfs/parameters

run() { echo "# $*"; "$@"; }
st() { echo; echo "## zpool status -v $1"; zpool status -v "$1" | sed 's/^/   /'; echo; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
check() {
	bad=0
	for i in $(seq $N); do
		s=$(sha256sum /$P/f$i 2>/dev/null | cut -d' ' -f1)
		[ "$s" = "$(sed -n "${i}p" $D/sums)" ] || { bad=$((bad + 1)); echo "   f$i: checksum mismatch or read error"; }
	done
	echo "-> $bad of $N files damaged"
}

zinject -c all >/dev/null 2>&1
zpool destroy -f $P 2>/dev/null
zpool destroy -f $P2 2>/dev/null

###########################################################################
step "PART A: the old drive's reads fail during zpool attach -s"
step "A1. pool: data drive a + special drive s, $N files"
rm -rf $D; mkdir -p $D
truncate -s 256M $D/a $D/b $D/s
run zpool create -f -o ashift=12 -O compression=off -O primarycache=metadata $P $D/a special $D/s ||
    die "could not create $P"
for i in $(seq $N); do dd if=/dev/urandom of=/$P/f$i bs=128k count=8 status=none; done
echo "# (wrote f1..f$N, 1 MiB each)"
for i in $(seq $N); do sha256sum /$P/f$i | cut -d' ' -f1; done >$D/sums
run zpool export $P
run zpool import -d $D $P || die "import failed"
st $P

step "A2. every read of a fails; zpool attach -s $P a b (sequential rebuild)"
echo 0 > $PARM/zfs_rebuild_scrub_enabled
run zinject -d $D/a -e io -T read -f 100 $P
run zpool attach -s $P $D/a $D/b || die "attach failed"
run zpool wait -t resilver $P
st $P

step "A3. the read errors stop: does a still hold the files?"
run zinject -c all
check
abad=$bad
st $P

step "A4. zpool detach $P a (b would be the only copy)"
if run zpool detach $P $D/a; then
	detached=1
	echo "-> detach accepted"
else
	detached=0
	echo "-> detach refused: b doesn't hold the data yet"
fi
st $P
if [ $detached = 0 ]; then
	step "A5. scrub (a reads again: the data is copied to b), then detach a"
	run zpool scrub -w $P
	st $P
	run zpool detach $P $D/a || die "detach after the scrub failed"
fi
step "A6. b alone: export, import, check every file"
run zpool export $P
run zpool import -d $D $P || die "import failed"
check
bbad=$bad
st $P
echo 1 > $PARM/zfs_rebuild_scrub_enabled
zpool destroy -f $P
rm -rf $D

if [ $abad -gt 0 ]; then
	resA="BUG" msgA="A: the rebuild overwrote the old drive, $abad of $N files damaged"
elif [ $detached = 1 ] || [ $bbad -gt 0 ]; then
	resA="BUG" msgA="A: detach accepted after a rebuild that couldn't read the old drive, $bbad of $N files damaged"
else
	resA="OK" msgA="A: the old drive kept its data, detach refused until a scrub copied it, all $N files intact"
fi
echo "-> part $msgA"

###########################################################################
step "PART B: the old drive fails writes during zpool replace -s to a hot spare"
step "B1. pool: old drive + hot spare, file A (32 MiB)"
rm -rf $D2; mkdir -p $D2/old $D2/new $D2/ref
truncate -s 512M $D2/old/f $D2/new/f
dd if=/dev/urandom of=$D2/ref/A bs=1M count=32 status=none
dd if=/dev/urandom of=$D2/ref/B bs=1M count=32 status=none
echo 1 > $PARM/zfs_rebuild_scrub_enabled
run zpool create -f $P2 $D2/old/f spare $D2/new/f || die "could not create $P2"
run cp $D2/ref/A /$P2/A
run zpool sync $P2
st $P2

step "B2. rebuild paused; zpool replace -s $P2 old spare"
echo 1 > $PARM/zfs_scan_suspend_progress
run zpool replace -s $P2 $D2/old/f $D2/new/f || die "replace failed"
st $P2

step "B3. writes to old fail without reaching it; write file B (lands on the spare only)"
run zinject -d $D2/old/f -e io-prefail -T write $P2
run cp $D2/ref/B /$P2/B
run zpool sync $P2
run zinject -c all
st $P2

step "B4. resume the rebuild; wait for it and the scrub after it"
echo 0 > $PARM/zfs_scan_suspend_progress
run zpool wait -t resilver $P2
run zpool wait -t scrub $P2
st $P2
run zpool export $P2

step "B5. the old drive is gone: import from the spare alone, check A and B"
run rm $D2/old/f
lost=
run zpool import -d $D2/new $P2 || echo "-> import reported an error"
if zpool list $P2 >/dev/null 2>&1; then
	st $P2
	for f in A B; do
		if cmp -s $D2/ref/$f /$P2/$f; then echo "   $f: intact"; else echo "   $f: damaged or unreadable"; lost="$lost $f"; fi
	done
	run zpool export $P2 || zpool export -f $P2
else
	lost=" A B (pool did not import)"
fi
if [ -n "$lost" ]; then
	resB="BUG" msgB="B: the rebuild copied stale data over the spare, lost:$lost"
else
	resB="OK" msgB="B: the spare alone holds A and B"
fi
echo "-> part $msgB"

###########################################################################
step "RESULT"
echo "part $msgA"
echo "part $msgB"
if [ $resA = BUG ] && [ $resB = BUG ]; then
	echo "RESULT BUG: both rebuild cases destroyed data; $msgA; $msgB"
	exit 1
fi
if [ $resA = OK ] && [ $resB = OK ]; then
	echo "RESULT OK: both rebuild cases kept the data; $msgA; $msgB"
	exit 0
fi
echo "RESULT BUG: one rebuild case destroyed data; $msgA; $msgB"
exit 1
