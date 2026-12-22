#!/bin/bash
# demo.sh -- openzfs/zfs#20330 (@kiruba94), its second fix: when sa_setup()
# fails after it has loaded some SA layouts, its failure path destroys the
# layout AVL trees with the layouts still in them: a VERIFY panic on debug
# builds (VERIFY0(tree->avl_numnodes) in avl_destroy()), a leak on release.
#
# The pool image salay.img.gz (64M, gzip) holds pool "salay" with a
# filesystem salay/fs (a file, a directory, a symlink and an SA xattr, so
# four SA layouts).  One entry of its SA layouts ZAP, the one the ZAP cursor
# returns last, was rewritten with 8-byte integers instead of 2-byte ones
# (craft.sh.txt, with the libzpool helper sazap.c.txt; block checksums are
# valid).  sa_setup() adds the other three layouts, then its zap_lookup() of
# that entry fails with EINVAL.  This is a damaged pool, so the right outcome
# is a clean error.
#
# Steps: import the pool unmounted; `zfs mount salay/fs` twice (each runs
# sa_setup() and fails); the pool must stay healthy and export.
# Builds:
#   repro: master (the PR's base) -> the first mount hits the VERIFY in
#          avl_destroy() and hangs, "RESULT BUG"
#   fixed: the PR head -> both mounts fail cleanly, the pool exports,
#          "RESULT OK"
set -u
. /etc/demo-env 2>/dev/null
P=salay D=/var/tmp/salay
x() { echo "# $*"; "$@"; }
status() { echo "# zpool status -v $P"; zpool status -v $P; }
kmsg() { dmesg | grep -E 'VERIFY|PANIC|BUG:|Oops|avl_destroy' | head -5; }
bad=0

echo "=== openzfs/zfs#20330: sa_setup() failing after some SA layouts loaded ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null))"
zpool destroy -f $P 2>/dev/null
rm -f $D/d0; mkdir -p $D
echo; echo "----- 1. the damaged pool image: import it unmounted"
echo "# gunzip -c /demo/salay.img.gz > $D/d0"
gunzip -c /demo/salay.img.gz > $D/d0 || { echo "RESULT ERROR: no pool image"; exit 2; }
x zpool import -N -d $D $P || { echo "RESULT ERROR: zpool import failed"; exit 2; }
status
dmesg -C

for i in 1 2; do
	echo; echo "----- $((i + 1)). zfs mount $P/fs (attempt $i): sa_setup() must fail cleanly"
	echo "# zfs mount $P/fs"
	zfs mount $P/fs > $D/out 2>&1 & p=$!
	for k in $(seq 30); do [ -d /proc/$p ] || break; sleep 1; done
	if [ -d /proc/$p ]; then
		cat $D/out
		echo "   zfs mount still running after 30 s; kernel:"
		kmsg | sed 's/^/   /'
		echo "RESULT BUG: zfs mount hung in sa_setup()'s failure path: $(kmsg | grep -m1 -E 'VERIFY|PANIC')"
		exit 0
	fi
	wait $p; rc=$?
	echo "   $(cat $D/out) (exit $rc)"
	[ $rc -ne 0 ] || { echo "   (the mount succeeded on a damaged SA layouts ZAP?)"; bad=$((bad + 1)); }
	k=$(kmsg)
	[ -z "$k" ] || { echo "   kernel: $k"; bad=$((bad + 1)); }
done

echo; echo "----- end state"
x zfs get -H -o property,value mounted $P/fs
status
x zpool export $P || bad=$((bad + 1))
if [ $bad -eq 0 ]; then
	echo "RESULT OK: both mounts failed cleanly in sa_setup() (no kernel message), the pool stayed healthy and exported"
else
	echo "RESULT BUG: $bad check(s) failed (see above)"
fi
