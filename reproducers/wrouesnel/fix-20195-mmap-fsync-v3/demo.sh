#!/bin/bash
# demo.sh -- wrouesnel/fix-20195-mmap-fsync-v3 (openzfs/zfs#20195, Linux).
# Page 0 of a file holds 'A' (synced).  The demo stores 'B' over it through a
# MAP_SHARED mapping, starts an async (WB_SYNC_NONE) writeback of the page,
# and, once the page is clean and under writeback (its zfs_putpage() waits
# in dmu_tx_assign()), calls the sync function.  The pool is frozen (as the
# ZIL replay tests do: from then on only the intent log reaches the disks),
# and the vdev files are copied the moment the sync call returns: that copy
# is what a crash at that moment leaves.  The copy is imported, which
# replays the ZIL, and page 0 is printed.
#   throttle fdatasync|fsync|msync: the putpage waits on the dirty data limit
#            (zfs_dirty_data_max 16M, a slow main vdev via zinject -D)
#   quota fdatasync: the putpage waits past a refquota and then fails EDQUOT
# master: the sync call returns 0 at once and the crash image holds 'A':
#         the store it returned 0 for is lost (quota: also no error later
#         for the first call).
# fix:    the sync call waits for the writeback and logs the page (the crash
#         image holds 'B'), or returns the putpage's error (quota: EDQUOT).
set -u
. /etc/demo-env 2>/dev/null
P=tp20195 PRM=/sys/module/zfs/parameters
W=/var/tmp/w20195 F=/$P/fs/f
FSGAP=/demo/fsgap
x() { echo "# $*"; "$@"; }
die() { echo "RESULT ERROR: $*"; exit 2; }
odmax=$(cat $PRM/zfs_dirty_data_max) odscale=$(cat $PRM/zfs_delay_scale)
restore() { zinject -c all >/dev/null 2>&1; echo $odmax >$PRM/zfs_dirty_data_max; echo $odscale >$PRM/zfs_delay_scale; }
page() {	# what page 0 of $F holds
	local a b
	a=$(head -c 4096 $F | tr -d -c A | wc -c) b=$(head -c 4096 $F | tr -d -c B | wc -c)
	echo "  page 0 of $F: $(head -c 24 $F | od -An -c | tr -s ' ')...  ('A' x $a, 'B' x $b of 4096)"
	[ "$b" = 4096 ]
}

attempt() {	# MODE SYNC: 0 done, 2 setup miss; sets rc (the sync's verdict)
	local mode=$1 sync=$2
	zpool destroy -f $P 2>/dev/null; restore
	rm -f $W/live/* $W/img/*
	truncate -s 512M $W/live/main; truncate -s 128M $W/live/slog	# small: busybox cp copies them in full
	x zpool create -f -o ashift=12 -O compression=off -O atime=off $P $W/live/main log $W/live/slog || die "zpool create"
	x zfs create $P/fs || die "zfs create"
	x $FSGAP $F prep || die "prep"	# page 0 = 'A', fsync (also makes the ZIL header)
	x zpool sync $P
	x zpool freeze $P
	local chunk=1048576 blk=50
	if [ $mode = throttle ]; then
		echo $((16 << 20)) >$PRM/zfs_dirty_data_max; echo "# zfs_dirty_data_max=16M"
		echo 0 >$PRM/zfs_delay_scale; echo "# zfs_delay_scale=0 (a blocked write waits for the txg)"
	else
		local ref; ref=$(zfs get -Hp -o value referenced $P/fs)
		x zfs set refquota=$((ref + 65536)) $P/fs
		chunk=131072 blk=10
	fi
	x zinject -d $W/live/main -D 100:1 $P >/dev/null
	echo "# $FSGAP $F run $sync wait   (store 'B' via mmap, async writeback, $sync; crash image when it returns)"
	FSGAP_CHUNK=$chunk FSGAP_BLOCK_MS=$blk \
	    FSGAP_HOOK="cp $W/live/main $W/live/slog $W/img/ && zinject -c all >/dev/null" \
	    $FSGAP $F run $sync wait 2>&1 | sed 's/^/  /'
	rc=${PIPESTATUS[0]}
	restore
	[ $rc = 2 ] && { echo "  (the writeback wasn't caught in dmu_tx_assign(): again)"; zpool destroy -f $P; return 2; }
	echo "# the live pool, after the writeback finished:"
	page
	return 0
}

lost=0 bad=0 summary=
onecase() {
	local mode=$1 sync=$2 t
	echo; echo "=== case: $mode $sync"
	for t in 1 2 3; do attempt $mode $sync && break; done
	[ $rc = 2 ] && die "$mode $sync: the async writeback never waited in dmu_tx_assign()"
	x zpool export $P || x zpool export -f $P
	echo "## crash image: import the copy taken when $sync returned (replays the ZIL)"
	x zpool import -f -d $W/img $P || die "import of the crash image failed"
	if page; then
		v="durable (crash image holds 'B')"
	elif [ $rc = 3 ]; then
		v="reported ($sync returned an error; crash image holds 'A')"
	else
		v="LOST ($sync returned 0; crash image holds 'A')"; lost=$((lost + 1))
	fi
	x zpool status -v $P
	x zpool destroy -f $P
	echo "  -> $mode $sync: $v"
	summary+="  $mode $sync: $v"$'\n'
}

echo "=== #20195: sync calls vs a mapped page under async writeback ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build), kernel $(uname -r))"
[ -r /proc/kpageflags ] || die "no /proc/kpageflags"
zpool destroy -f $P 2>/dev/null
mkdir -p $W; mountpoint -q $W || mount -t tmpfs -o size=1500m tmpfs $W || die "tmpfs"
mkdir -p $W/live $W/img
onecase throttle fdatasync
onecase throttle fsync
onecase throttle msync
onecase quota fdatasync
echo; echo "=== summary"; printf '%s' "$summary"
if [ $lost -gt 0 ]; then
	echo "RESULT BUG: a sync call returned 0 but the crash image lost the mmap store ($lost of 4 cases LOST)"
	exit 1
fi
echo "RESULT OK: every sync call covered the page under async writeback (the store is durable, or the sync call returned the error)"
