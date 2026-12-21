#!/bin/bash
# demo.sh -- openzfs/zfs#20333 (@pirate): ZTS arc/dbufstats_002_pos writes a
# 1 MiB file, syncs, and counts the file's dbufs in the dbufs kstat: it
# expects them all on the MRU list (mfu count 0), then reads the file a
# second later and expects some on the MFU list. Master's test filters the
# kstat by object number only ("-F object=$objid"), but the kstat lists the
# dbufs of every objset of every pool, and object numbers are only unique
# within an objset. In CI the MOS of the test pool had a ZAP with that
# number and 2 MFU dbufs, and the first check failed with "0 != 2". The PR
# filters by pool, objset and object.
#
# The two builds' ZFS code is the same; what differs is the test. The image
# carries each commit's dbufstats_002_pos.ksh (/demo/zts/LABEL/) and runs the
# booted build's one with ksh93 and a small stand-in for the ZTS library
# (/demo/zts/include/libtest.shlib; its dbufstat is an awk filter over the
# dbufs kstat with the same exact-match -F field=value filters).
#
# The collision, made on purpose before each run: a sibling file system
# $pool/sib holds a 256 KiB file (2 dbufs), read twice a second apart before
# each run so its dbufs are on the MFU list. $TESTPOOL/$TESTFS is created fresh for each run,
# so the test's file gets the same object number (2) as the sibling's.
# Run as root:  /demo/demo.sh      about 30 seconds.
# What you will see, 3 runs, each after the sibling's object number and MFU
# count:
#   repro build (8596f6343c = master's test): "mfu count is 2" before the
#     read (the sibling's dbufs), "FAIL: Compared mfu count should be equal: 0 != 2" (CI's message),
#     3/3: "RESULT BUG"
#   fixed build (#20333 head ad8718d43d): the filter line
#     "pool=...,objset=N,object=2", mfu 0 before the read and 8 after, PASS
#     3/3: "RESULT OK"
# End state: zpool status -v of the pool, then the pool is exported.
set -u
. /etc/demo-env 2>/dev/null
build=${DEMO_BUILD:-${1:-repro}}
T=/demo/zts/$build/dbufstats_002_pos.ksh
[ -f "$T" ] || { echo "RESULT ERROR: no test for build '$build' ($T)"; exit 2; }
d=/var/tmp/p333d; pool=p333
V=${DEMO_DISK:-$d/v0}
zpool destroy -f $pool 2>/dev/null; rm -rf $d; mkdir -p $d
[ -n "${DEMO_DISK:-}" ] || truncate -s 1G $V
export STF_SUITE=/demo/zts TESTPOOL=$pool TESTFS=testfs TESTDIR=$d/testdir
echo "# setup (as arc/setup.ksh): pool $pool on $V"
zpool create -f -o cachefile=none $pool $V ||
    { echo "RESULT ERROR: could not create pool $pool on $V"; exit 2; }
echo "# the collision: $pool/sib with a 256 KiB file, read twice 1 s apart before each run"
zfs create -o mountpoint=$d/sib $pool/sib && file_write -o create -f $d/sib/file -b 131072 -c 2 -d R &&
    zpool sync ||
    { echo "RESULT ERROR: could not set up the sibling file system"; exit 2; }
sibos=$(zfs get -Hpo value objsetid $pool/sib); sibobj=$(stat -c %i $d/sib/file)
echo "# the counting lines of the test ($T):"
grep -n 'dbufstat\|filter=\|objid=' $T | sed 's/^/  /'
fail=0 pass=0
for i in 1 2 3; do
	echo
	zfs destroy -r $pool/$TESTFS 2>/dev/null
	zfs create -o mountpoint=$TESTDIR $pool/$TESTFS
	# (re)read the sibling's file twice, 1 s apart, right before each run,
	# so its dbufs are cached and on the MFU list when the test starts
	cat $d/sib/file >/dev/null; sleep 1; cat $d/sib/file >/dev/null
	sib_mfu=$(awk -v os=$sibos -v ob=$sibobj '!h && / object / && / list / {for(i=1;i<=NF;i++)c[$i]=i;h=1;next}
	    h && $(c["objset"])==os && $(c["object"])==ob && $(c["list"])==3 {n++} END {print n+0}' /proc/spl/kstat/zfs/dbufs)
	echo "# run $i: sibling $pool/sib (objset $sibos) file object $sibobj: $sib_mfu dbufs on the MFU list;" \
	    "fresh $pool/$TESTFS (objset $(zfs get -Hpo value objsetid $pool/$TESTFS))"
	echo "# ksh $T"
	ksh $T; rc=$?
	case $rc in 0) pass=$((pass + 1)) ;; 1) fail=$((fail + 1)) ;; *) echo "(exit $rc)" ;; esac
done
echo
echo "# end state:"
zpool status -v $pool
zfs list -r -o name,objsetid,mountpoint $pool
zpool export $pool && echo "# pool $pool exported (on $V)"
echo
if [ $((pass + fail)) -ne 3 ]; then
	echo "RESULT ERROR: only $((pass + fail))/3 runs passed or failed"; exit 2
elif [ $fail -gt 0 ]; then
	echo "RESULT BUG: dbufstats_002_pos failed $fail/3 (it counted the sibling objset's MFU dbufs with the same object number as the test file's)"
else
	echo "RESULT OK: dbufstats_002_pos passed 3/3 (the sibling objset's MFU dbufs with the same object number were not counted)"
fi
