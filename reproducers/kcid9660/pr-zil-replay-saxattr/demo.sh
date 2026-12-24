#!/bin/bash
# demo.sh -- openzfs/zfs#19901, cause 1 (fix: #19902, @kcid9660).
# With xattr=sa and SA xattr logging (feature@zilsaxattr active,
# zfs_zil_saxattr=1: the defaults), an xattr set to an empty value is
# logged as a TX_SETSAXATTR with lr_size 0, which also means "remove".
# Replay removes the name; the synced state does not hold it, so the
# removal fails with ENOENT, replay stops, and everything logged after it
# in the file system is lost, fsynced data included.  The import succeeds;
# the only trace is "ZFS replay transaction error" in dmesg.  (Had the
# name existed with a value, replay would have deleted it.)
#
# The issue's script: "file" made and synced; `zpool freeze` (no txg
# reaches the disk after it); setfattr -n user.empty file; one byte written
# to file and fsynced (which commits file's records, the xattr's first);
# then "later" written and fsynced.  The crash: a copy of the vdev while
# the pool is imported (the synced state plus the log, as a power cut
# leaves it).  Importing the copy replays the log.
#   unfixed: replay stops at the xattr's record: user.empty is missing,
#            file is empty again, later is missing       -> RESULT BUG
#   fixed:   user.empty is there and empty, file has its byte, later is
#            there                                        -> RESULT OK
set -u
. /etc/demo-env 2>/dev/null
P=saxa D=/var/tmp/saxa FS=saxa/fs
F=/saxa/fs/file L=/saxa/fs/later REF=/tmp/saxa.later
SETF=/demo/bin/setfattr GETF=/demo/bin/getfattr
x() { echo "# $*"; "$@"; }
fail() { echo "RESULT ERROR: $*"; exit 2; }
# nerr: replay errors the kernel has logged for $FS so far
nerr() { dmesg | grep -c "ZFS replay transaction error [0-9]*, dataset $FS,"; }
lasterr() { dmesg | grep "ZFS replay transaction error [0-9]*, dataset $FS," | tail -n 1 | sed 's/^.*ZFS replay/ZFS replay/'; }
# why: the last replay error, as "ENOENT on TX_SETSAXATTR"
why() {
	local e t
	e=$(lasterr | sed 's/.*transaction error \([0-9]*\),.*/\1/')
	t=$(lasterr | sed 's/.*txtype \([0-9]*\).*/\1/')
	case $e in 2) e=ENOENT ;; *) e="error $e" ;; esac
	case $t in 21) t=TX_SETSAXATTR ;; *) t="txtype $t" ;; esac
	echo "$e on $t"
}
# xstate FILE: user.empty is "present and empty", "present: VALUE" or "missing (...)"
xstate() {
	local v rc
	v=$($GETF --absolute-names --only-values -n user.empty "$1" 2>/tmp/saxa.err)
	rc=$?
	if [ $rc != 0 ]; then echo "missing ($(head -n 1 /tmp/saxa.err))"
	elif [ -z "$v" ]; then echo "present and empty"
	else echo "present: '$v'"; fi
}

echo "=== openzfs/zfs#19901 cause 1: an empty SA xattr value in ZIL replay ($DEMO_BUILD build: $(head -n 1 /etc/zfshunt-build))"
[ -x $SETF ] && [ -x $GETF ] || fail "no $SETF or $GETF"
zpool destroy -f $P 2>/dev/null
mkdir -p $D/live $D/crash && rm -f $D/live/vdev $D/crash/vdev || fail "cannot prepare $D"
truncate -s 256M $D/live/vdev || fail "truncate failed"
x zpool create -f -o cachefile=none $P $D/live/vdev || fail "zpool create failed"
x zfs create -o xattr=sa $FS || fail "zfs create failed"
touch $F || fail "cannot create $F"
# a fsynced write first, so that the log has a header on disk before the
# freeze (else replay finds no log at all); creating the log also
# activates feature@zilsaxattr, which replay of the record needs
dd if=/dev/zero of=/$FS/seed bs=1 count=1 conv=fsync status=none || fail "seed write failed"
x zpool sync $P
fe=$(zpool get -H -o value feature@zilsaxattr $P)
zl=$(cat /sys/module/zfs/parameters/zfs_zil_saxattr 2>/dev/null)
echo "# feature@zilsaxattr=$fe zfs_zil_saxattr=$zl xattr=$(zfs get -H -o value xattr $FS)"
[ "$fe" = active ] || fail "feature@zilsaxattr is '$fe', not active"
[ "$zl" = 1 ] || fail "zfs_zil_saxattr is '$zl', not 1: SA xattrs are not logged"
x zpool freeze $P || fail "zpool freeze failed"
dd if=/dev/urandom of=$REF bs=4k count=1 status=none || fail "cannot write $REF"

echo
echo "# (frozen)"
x $SETF -n user.empty $F || fail "setfattr failed"
xs=$(xstate $F)
echo "# user.empty: $xs"
[ "$xs" = "present and empty" ] || fail "before the crash user.empty is not present and empty: $xs"
x dd if=/dev/zero of=$F bs=1 count=1 conv=notrunc,fsync status=none || fail "write to $F failed"
x dd if=$REF of=$L bs=4k count=1 conv=fsync status=none || fail "write of $L failed"

echo
echo "# crash: copy the vdev while the pool is imported"
x cp --sparse=always $D/live/vdev $D/crash/vdev || fail "copy failed"
x zpool export $P || fail "export failed"
zdb -e -p $D/crash -ivv $FS >/tmp/saxa.zil 2>&1
echo "# the crash image's log (zdb -ivv), record types in order:"
echo "    $(awk '$2 == "len" { printf "%s ", $1 }' /tmp/saxa.zil)"
echo "# the xattr's record (zdb prints XAT_VALUE NULL for a removal):"
awk '$2 == "len" { s = ($1 == "TX_SETSAXATTR") } s { $1 = $1; print "    " $0 }' /tmp/saxa.zil
awk '$1 == "XAT_NAME" && index($2, "empty") { n++ } END { exit n == 0 }' /tmp/saxa.zil ||
    fail "no TX_SETSAXATTR record for user.empty in the log"

echo
e0=$(nerr)
x zpool import -f -d $D/crash $P || fail "import of the crash image failed"
zpool status -v $P | sed 's/^/    /'
ne=$(($(nerr) - e0))
xs=$(xstate $F) sz=$(stat -c %s $F 2>/dev/null) lt=there
[ -e $L ] || lt=missing
[ -e $L ] && ! cmp -s $REF $L && lt=different
echo "# after replay: user.empty $xs; file: ${sz:-?} byte(s) (fsynced: 1); later: $lt"
[ $ne -gt 0 ] && echo "    dmesg: $(lasterr)"
x zpool export $P
echo
if [ $ne = 0 ] && [ "$xs" = "present and empty" ] && [ "$sz" = 1 ] && [ $lt = there ]; then
	echo "RESULT OK: xattr set to an empty value: after replay user.empty is present and empty, file has its fsynced byte, and later (fsynced after it) is there"
elif [ $ne -gt 0 ] || [ $lt != there ] || [ "$sz" != 1 ] || [ "${xs%% *}" = missing ]; then
	if [ $ne -gt 0 ]; then w="replay stopped ($(why))"; else w="replay completed"; fi
	echo "RESULT BUG: xattr set to an empty value: $w; user.empty $xs, file ${sz:-?} byte(s) (fsynced: 1), later (fsynced after it) $lt"
else
	echo "RESULT ERROR: unexpected state after replay: user.empty $xs, no replay error, file and later as fsynced"
	exit 2
fi
