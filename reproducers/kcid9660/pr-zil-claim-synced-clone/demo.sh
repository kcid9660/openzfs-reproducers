#!/bin/bash
# openzfs/zfs#19905: ZIL claim of a clone record whose TXG is already synced.
#
# A commit that gets an error from an indirect write waits for the TXG and
# then writes the rest of its list to the log.  A TX_CLONE_RANGE among
# those records is then in the log with its TXG already on disk.  Here the
# cloned blocks are also overwritten and their source truncated in that
# same TXG, so they are free on disk.  The next import claims the record's
# blocks anyway: a debug build (ZFS_DEBUG_ZIO_FREE) panics.
#
# The crash is a copy of the vdev taken while the pool is imported.
set -u
P=synced D=/var/tmp/synced FS=/synced/fs
PARAM=/sys/module/zfs/parameters
x() { echo "# $*"; "$@"; }
fail() { echo "RESULT ERROR: $*"; exit 2; }

echo "=== openzfs/zfs#19905: ZIL claim of a synced clone record ($DEMO_BUILD build: $(head -n 1 /etc/zfshunt-build 2>/dev/null))"
[ -e $PARAM/zfs_zil_fault_io ] || fail "no zfs_zil_fault_io tunable: not a debug build of this branch"
zpool destroy -f $P 2>/dev/null
mkdir -p $D/live $D/crash && rm -f $D/live/vdev $D/crash/vdev || fail "cannot prepare $D"
truncate -s 256M $D/live/vdev || fail "truncate failed"
x zpool create -f -o cachefile=none -o feature@block_cloning=enabled $P $D/live/vdev || fail "zpool create failed"
x zfs create -o compression=off -o recordsize=128k -o logbias=throughput -o atime=off $P/fs || fail "zfs create failed"
for f in srcdata w1 w2; do
	dd if=/dev/urandom of=$D/$f bs=128k count=4 status=none || fail "cannot write $D/$f"
done
dd if=$D/srcdata of=$FS/src bs=128k status=none || fail "cannot write src"
dd if=/dev/zero of=$FS/dst bs=128k count=4 status=none || fail "cannot write dst"
# a fsynced write, so that the log has a header on disk beforehand
dd if=/dev/zero of=$FS/zil bs=1 count=1 conv=fsync status=none || fail "seed write failed"
x zpool sync $P
# keep the timer from syncing the TXG under test on its own
old=$(cat $PARAM/zfs_txg_timeout)
echo 3600 > $PARAM/zfs_txg_timeout
x zpool sync $P

echo
echo "# one TXG: write dst, clone src over it, overwrite it, truncate src"
x dd if=$D/w1 of=$FS/dst bs=128k count=4 conv=notrunc status=none || fail "write of dst failed"
x clonefile -f $FS/src $FS/dst 0 0 524288 || fail "clonefile failed"
x dd if=$D/w2 of=$FS/dst bs=128k count=4 conv=notrunc status=none || fail "overwrite of dst failed"
x truncate -s 0 $FS/src || fail "truncate of src failed"
echo "# one injected indirect ZIL write error, then fsync(dst): the commit syncs"
echo "# the TXG and then writes the clone record to the log"
echo 1 > $PARAM/zfs_zil_fault_io
x /demo/fsyncf $FS/dst || fail "fsync of dst failed"
[ "$(cat $PARAM/zfs_zil_fault_io)" = 0 ] || fail "the injected write error was not consumed"
cmp -s $FS/dst $D/w2 || fail "dst does not hold its last contents before the crash"

echo
echo "# crash: copy the vdev while the pool is imported"
x cp --sparse=always $D/live/vdev $D/crash/vdev || fail "copy failed"
echo "$old" > $PARAM/zfs_txg_timeout
x zpool export $P || fail "export failed"
uber=$(zdb -lu $D/crash/vdev 2>/dev/null | awk '/^[ \t]*txg =/ && $3 > t { t = $3 } END { print t + 0 }')
ctxg=$(zdb -e -p $D/crash -ivv $P/fs 2>&1 | awk '$1 == "TX_CLONE_RANGE" && $4 == "txg" { gsub(",", "", $5); print $5; exit }')
[ -n "$ctxg" ] || fail "the crash image's log has no TX_CLONE_RANGE: this run does not test the bug"
echo "# the crash image: TX_CLONE_RANGE of TXG $ctxg in the log; newest uberblock TXG $uber"
[ "$ctxg" -le "$uber" ] || fail "the clone record's TXG $ctxg is not synced (uberblock $uber): this run does not test the bug"

echo
echo "# import: the unfixed debug build panics here, claiming the record's freed blocks"
x zpool import -f -d $D/crash $P || fail "import of the crash image failed"
bad=
cmp -s $FS/dst $D/w2 || bad="$bad dst differs from its last contents;"
[ ! -s $FS/src ] || bad="$bad src is not empty;"
x zpool scrub $P && x zpool wait -t scrub $P
zpool status -v $P | sed 's/^/    /'
zpool status $P | grep -q 'errors: No known data errors' || bad="$bad scrub reports errors;"
x zpool export $P || bad="$bad export failed;"
leaks=$(zdb -e -p $D/crash -bcc $P 2>&1 | grep -E 'No leaks|leaked|claim error' | head -n 3)
echo "    zdb -bcc: ${leaks:-no verdict}"
case $leaks in *"No leaks"*) ;; *) bad="$bad zdb: ${leaks:-no verdict};" ;; esac
echo
if [ -n "$bad" ]; then
	echo "RESULT BUG: the crash image imported but:${bad%;}"
else
	echo "RESULT OK: the crash image imports (the synced clone record of TXG $ctxg is not claimed); dst has its last contents, src is empty, scrub and zdb -bcc are clean"
fi
