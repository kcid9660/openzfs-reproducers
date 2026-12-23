#!/bin/bash
# demo.sh -- openzfs/zfs#19608 (@tigerblue77; issues #17968, #17146): a pool
# from which a vdev was removed keeps a mapping of the removed vdev's blocks in
# the MOS, and every import reads it.  On master the read is wrapped in VERIFY0,
# so an unreadable mapping doesn't fail the import: it panics FreeBSD and leaves
# the import hung forever on Linux.
#
#   pools A*: every copy of the mapping's data block is overwritten: the mapping
#             is gone, and no import option can succeed
#   pools B*: only the newest version of the MOS dnode block that holds the
#             mapping object is overwritten: the pool is good one txg back
#
# Each import attempt gets a pool of its own, since after a hung import the next
# one of the same pool only says "no such pool available".
#
# Builds:
#   bug  the openzfs/zfs master commit the PR is based on
#        -> every import attempt fails the VERIFY and never returns, including
#           -o readonly=on and -F, so pool B-F can't be rewound
#        -> "RESULT BUG: VERIFY failed and the import hung ..."
#   fix  the head of #19608
#        -> A: "cannot import: I/O error", the system stays usable, and the
#           pool imports again once the block is restored
#        -> B-F: `zpool import -F` recovers the pool, file intact, clean scrub
#        -> "RESULT OK: the import failed with an I/O error ..."
# Run as root:  /demo/demo.sh       about 2 minutes.
set -u
. "$(dirname "$0")/lib.sh"
POOLS="A A-ro A-F A-list B B-F"
for p in $POOLS other; do zpool destroy -f $p 2>/dev/null; done
rm -rf $D; mkdir -p $D/other $D/old; for p in $POOLS; do mkdir -p $D/$p; done
declare -A SUM

# mkpool NAME: a pool on file "old", a file on it, then "old" removed
mkpool() {
	local p=$1
	truncate -s 256M $D/old/$p $D/$p/new
	run zpool create -f -O compression=off -O mountpoint=/$p $p $D/old/$p || die "create $p"
	run dd if=/dev/urandom of=/$p/file bs=1M count=16 status=none
	run zpool sync $p
	run zpool add -f $p $D/$p/new || die "add"
	run zpool remove -w $p $D/old/$p || die "remove"
	run zpool sync $p
	SUM[$p]=$(sum /$p/file); echo "-> sha256 of /$p/file: ${SUM[$p]}"
}
# damageA NAME: export NAME, overwrite every copy of the mapping's data block
damageA() {
	local p=$1 m
	run zpool export $p; rm -f $D/old/$p; cp $D/$p/new $D/$p.good
	m=$(mapobj $D/$p $p); [ -n "$m" ] || die "no mapping object found"
	echo "-> zdb: the mapping of the removed vdev is MOS object $m, its data block:"
	zdb -e -p $D/$p -dddddd $p $m 2>/dev/null | grep -E '^ *[0-9a-f]+ +L[0-9]' >$D/blk
	cut -c1-90 $D/blk
	[ "$(dvas <$D/blk | wc -l)" -ge 2 ] || die "expected at least 2 copies"
	dvas <$D/blk | smash $D/$p/new
}
# damageB NAME: sync until the MOS dnode block with the mapping's dnode has been
# rewritten, so that an earlier txg has another, intact version of it; export and
# overwrite every copy of the newest version
damageB() {
	local p=$1 m v0 v1 i
	m=$(zdb -C $p 2>/dev/null | awk '/com.delphix:indirect_object/ { print $2; exit }')
	live() { zdb -dddddd $p 0 2>/dev/null | grep -E "^ *$(printf %x $((m / 32 * 16384))) +L0 " | dvas | tr '\n' ' '; }
	v0=$(live)
	for i in $(seq 40); do zfs snapshot $p@s$i; zpool sync $p; v1=$(live); [ "$v1" != "$v0" ] && break; done
	[ "$v1" != "$v0" ] || die "the dnode block did not change"
	run zpool export $p; rm -f $D/old/$p
	dnblock $D/$p $p $m >$D/blk
	echo "-> zdb: the newest MOS dnode block with the mapping (object $m):"; cut -c1-90 $D/blk
	dvas <$D/blk | smash $D/$p/new
}

step "1. pool A: write a file, add a second vdev, remove the first"
mkpool A
st A

step "2. overwrite every copy of the mapping object's data block"
damageA A
echo; echo "-> three more pools, made and damaged in the same way: A-ro, A-F, A-list"
for p in A-ro A-F A-list; do mkpool $p >$D/log 2>&1; damageA $p >>$D/log 2>&1 || { cat $D/log; die "$p"; }; done

step "3. import: plain, readonly=on, -F, and only listing the pools"
hung=0 clean=0
for o in "A A" "A-ro -o readonly=on A-ro" "A-F -F A-F" "A-list"; do
	set -- $o; p=$1; shift
	try $D/$p "$@"
	[ $HUNG = 1 ] && [ $NEWV -gt 0 ] && hung=$((hung + 1))
	# listing exits 0 and shows the pool as FAULTED; the others must fail.  -F
	# goes back to txgs that still need the removed vdev, so it names a device
	if [ $HUNG = 0 ] && [ $NEWV = 0 ]; then
		if [ $# = 0 ]; then grep -q 'state: FAULTED' $D/out && clean=$((clean + 1))
		else [ $RC -ne 0 ] && grep -qE 'I/O error|devices is currently unavailable' $D/out && clean=$((clean + 1)); fi
	fi
done
echo; echo "-> of 4 attempts: $hung failed a VERIFY and hung, $clean failed cleanly"

step "4. pools B and B-F: the same removal, but only the newest dnode block overwritten"
mkpool B
st B
damageB B
echo; echo "-> B-F: made and damaged in the same way"
mkpool B-F >$D/log 2>&1; damageB B-F >>$D/log 2>&1 || { cat $D/log; die "B-F"; }

step "5. import pool B, and pool B-F with -F"
try $D/B B; bplain=$HUNG
grep -q 'Recovery is possible' $D/out && offered=1 || offered=0
try $D/B-F -F B-F; bF=$HUNG
recovered=0
if [ $HUNG = 0 ] && [ $RC = 0 ]; then
	S=$(sum /B-F/file); echo "-> sha256 of /B-F/file: $S"; echo "   expected:             ${SUM[B-F]}"
	run zpool scrub -w B-F
	st B-F
	[ "$S" = "${SUM[B-F]}" ] && zpool status -v B-F | grep -q 'repaired 0B .* with 0 errors' &&
	    zpool status -v B-F | grep -q 'No known data errors' && recovered=1
	run zpool export B-F
fi

step "6. is the system still usable?"
truncate -s 128M $D/other/v
usable=0
echo "# zpool create, write, scrub, export of another pool"
timeout 60 sh -c "zpool create -f -O mountpoint=/other other $D/other/v && dd if=/dev/urandom of=/other/f bs=1M count=8 status=none && zpool scrub -w other && zpool status -v other && zpool export other" 2>&1 | sed 's/^/   /'
[ "${PIPESTATUS[0]}" = 0 ] && usable=1
echo "-> another pool works: $([ $usable = 1 ] && echo yes || echo no)"
stuck=$(ps -o stat,comm 2>/dev/null | awk '$1 ~ /^D/ && $2 == "zpool"' | wc -l)
echo "-> zpool processes stuck in the kernel: $stuck"

if [ $hung -gt 0 ] || [ "$bplain" = 1 ] || [ "$bF" = 1 ]; then
	echo
	echo "RESULT BUG: VERIFY failed and the import hung: $hung of 4 attempts on pool A (plain, readonly=on, -F, listing), and -F on pool B-F, good one txg back, $([ "$bF" = 1 ] && echo hung too || echo failed); $stuck zpool processes are stuck until a reboot"
	exit 0
fi

step "7. restore the block of pool A and import again"
cp $D/A.good $D/A/new
try $D/A A; [ $RC = 0 ] || { echo "RESULT FAIL: the restored pool doesn't import"; exit 0; }
S=$(sum /A/file); echo "-> sha256 of /A/file: $S"; echo "   expected:           ${SUM[A]}"
run zpool scrub -w A
st A
AOK=0; [ "$S" = "${SUM[A]}" ] && zpool status -v A | grep -q 'repaired 0B .* with 0 errors' && AOK=1
run zpool export A

echo
if [ $clean = 4 ] && [ $offered = 1 ] && [ $recovered = 1 ] && [ $usable = 1 ] && [ $AOK = 1 ] && [ "$stuck" = 0 ] && [ "$(verifies)" = 0 ]; then
	echo "RESULT OK: the import failed with an I/O error (4 of 4 attempts on pool A, no VERIFY, nothing stuck); zpool import -F recovered pool B-F with its file intact and a clean scrub; pool A imports again once its block is restored"
else
	echo "RESULT FAIL: clean failures $clean/4, recovery offered $offered, B-F recovered $recovered, other pool $usable, A after restore $AOK, stuck $stuck, VERIFYs $(verifies)"
fi
