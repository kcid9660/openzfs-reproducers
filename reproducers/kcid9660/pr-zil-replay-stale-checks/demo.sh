#!/bin/bash
# demo.sh -- openzfs/zfs#19901, causes 2 and 3 (fix: #19903, @kcid9660).
# ZIL replay checks a file flag or a project ID again, against the state of
# the last synced txg.  When the change that made an operation legal is not
# in the log, replay rejects the operation, stops, and drops everything
# logged after it in that file system, fsynced files included.  The import
# succeeds; the only trace is "ZFS replay transaction error" in dmesg.
#
# One pool, two file systems, one crash:
#   imm   chattr -i f; rm f               replay: EPERM on TX_REMOVE
#   proj  zfs project -C -k d; mv m d/m   replay: EXDEV on TX_RENAME
#         (d inherited project 5 before the crash, m has project 0)
# then in each a file "later", written and fsynced.
#
# Why the log has the remove or rename but not the TX_SETATTR before it:
# a TX_SETATTR is an async record on its object's own list (sync only
# while that file is open O_SYNC).  A remove or rename is a sync record,
# so the fsync of "later" writes it, along with later's own records only.
#   imm:  removing f's last link calls zil_remove_async() on f, which
#         discards f's pending async records: the TX_SETATTR of chattr -i
#         never reaches the log.
#   proj: the TX_SETATTR is on d's list; nothing commits d's list before
#         the crash.
# The crash: `zpool freeze` (no txg reaches the disk after it) and, after
# the fsyncs, a copy of the vdev while the pool is imported: the synced
# state plus the log, as a power cut leaves it.  (Exporting the frozen pool
# instead would first commit every pending record, d's TX_SETATTR too.)
# Importing the copy replays the log.
#   unfixed: replay stops in both: f is back, m is outside d, both later
#            files are missing                          -> RESULT BUG
#   fixed:   f is gone, m is in d, both later files are there -> RESULT OK
set -u
. /etc/demo-env 2>/dev/null
P=stale D=/var/tmp/stale
I=/$P/imm J=/$P/proj REF=/tmp/stale.later
CHATTR=/demo/bin/chattr LSATTR=/demo/bin/lsattr
x() { echo "# $*"; "$@"; }
fail() { echo "RESULT ERROR: $*"; exit 2; }
# nerr DATASET: replay errors the kernel has logged for it so far
nerr() { dmesg | grep -c "ZFS replay transaction error [0-9]*, dataset $1,"; }
# why DATASET: its last replay error, as "EPERM on TX_REMOVE"
why() {
	local l e t
	l=$(dmesg | grep "ZFS replay transaction error [0-9]*, dataset $1," | tail -n 1)
	e=$(echo "$l" | sed 's/.*transaction error \([0-9]*\),.*/\1/')
	t=$(echo "$l" | sed 's/.*txtype \([0-9]*\).*/\1/')
	case $e in 1) e=EPERM ;; 2) e=ENOENT ;; 18) e=EXDEV ;; *) e="error $e" ;; esac
	case $t in 5) t=TX_REMOVE ;; 8) t=TX_RENAME ;; 11) t=TX_SETATTR ;; *) t="txtype $t" ;; esac
	echo "$e on $t"
}
# recs DATASET: the record types in its log on the crash image, in order
recs() { zdb -e -p $D/crash -ivv "$1" 2>&1 | awk '$2 == "len" { printf "%s ", $1 }'; }
# projof DIR: project ID and inherit flag, as "5P" or "5-"
projof() { zfs project -d "$1" 2>&1 | awk '{ print $1 $2 }'; }
lsdir() { ls -A "$1" | grep -v '^seed$' | tr '\n' ' '; }

echo "=== openzfs/zfs#19901 causes 2-3: stale flag and project ID checks in ZIL replay ($DEMO_BUILD build: $(head -n 1 /etc/zfshunt-build))"
[ -x $CHATTR ] && [ -x $LSATTR ] || fail "no $CHATTR or $LSATTR"
zpool destroy -f $P 2>/dev/null
mkdir -p $D/live $D/crash && rm -f $D/live/vdev $D/crash/vdev || fail "cannot prepare $D"
truncate -s 256M $D/live/vdev || fail "truncate failed"
x zpool create -f -o cachefile=none $P $D/live/vdev || fail "zpool create failed"
x zfs create $P/imm && x zfs create $P/proj || fail "zfs create failed"
touch $I/f $J/m && mkdir $J/d || fail "cannot create f, m, d"
x $CHATTR +i $I/f || fail "chattr +i failed"
x zfs project -s -p 5 $J/d || fail "zfs project -s failed"
case $($LSATTR -d $I/f 2>&1 | awk '{ print $1 }') in
*i*) ;;
*) fail "f is not immutable: $($LSATTR -d $I/f 2>&1)" ;;
esac
[ "$(projof $J/d)" = 5P ] || fail "d does not inherit project 5: $(zfs project -d $J/d 2>&1)"
ino=$(stat -c %i $J/m)
# a fsynced write in each file system, so that its log has a header on
# disk before the freeze (else replay finds no log at all)
for fs in $I $J; do
	dd if=/dev/zero of=$fs/seed bs=1 count=1 conv=fsync status=none || fail "seed write in $fs failed"
done
x zpool sync $P
x zpool freeze $P || fail "zpool freeze failed"
dd if=/dev/urandom of=$REF bs=4k count=1 status=none || fail "cannot write $REF"

echo
echo "# (frozen)"
x $CHATTR -i $I/f || fail "chattr -i failed"
x rm $I/f || fail "rm failed"
x zfs project -C -k $J/d || fail "zfs project -C failed"
[ "$(projof $J/d)" = 5- ] || fail "d still inherits its project: $(zfs project -d $J/d 2>&1)"
x mv $J/m $J/d/m || fail "mv failed"
# GNU mv copies when rename fails with EXDEV: it must have been a rename
[ "$(stat -c %i $J/d/m 2>/dev/null)" = "$ino" ] || fail "mv did not rename m (new inode)"
for fs in $I $J; do
	x dd if=$REF of=$fs/later bs=4k count=1 conv=fsync status=none || fail "write of $fs/later failed"
done

echo
echo "# crash: copy the vdev while the pool is imported"
x cp --sparse=always $D/live/vdev $D/crash/vdev || fail "copy failed"
x zpool export $P || fail "export failed"
ri=$(recs $P/imm) rj=$(recs $P/proj)
echo "# the crash image's log (zdb -ivv), record types in order:"
echo "    $P/imm:  ${ri:-none}"
echo "    $P/proj: ${rj:-none}"
case " $ri" in *" TX_REMOVE "*) ;; *) fail "no TX_REMOVE in $P/imm's log" ;; esac
case " $rj" in *" TX_RENAME "*) ;; *) fail "no TX_RENAME in $P/proj's log" ;; esac
# with the chattr's or the project change's TX_SETATTR ahead of the remove
# or rename, replay would clear the flag first and the run would test
# nothing.  (A TX_SETATTR after it is later's own: dd truncates the file
# it creates.)
case " $ri" in *" TX_SETATTR "*" TX_REMOVE "*) fail "a TX_SETATTR precedes the TX_REMOVE in $P/imm's log: this run does not test the bug" ;; esac
case " $rj" in *" TX_SETATTR "*" TX_RENAME "*) fail "a TX_SETATTR precedes the TX_RENAME in $P/proj's log: this run does not test the bug" ;; esac

echo
ei=$(nerr $P/imm) ej=$(nerr $P/proj)
x zpool import -f -d $D/crash $P || fail "import of the crash image failed"
zpool status -v $P | sed 's/^/    /'
ni=$(($(nerr $P/imm) - ei)) nj=$(($(nerr $P/proj) - ej))
echo "# after replay:"
echo "    $I: $(lsdir $I)$([ -e $I/f ] && echo " (f: $($LSATTR -d $I/f 2>&1 | awk '{ print $1 }'))")"
echo "    $J: $(lsdir $J)  d: $(lsdir $J/d) (d: project $(projof $J/d))"
[ $ni -gt 0 ] && echo "    dmesg: $(dmesg | grep "replay transaction error [0-9]*, dataset $P/imm," | tail -n 1 | sed 's/^.*ZFS replay/ZFS replay/')"
[ $nj -gt 0 ] && echo "    dmesg: $(dmesg | grep "replay transaction error [0-9]*, dataset $P/proj," | tail -n 1 | sed 's/^.*ZFS replay/ZFS replay/')"

li=there lj=there
cmp -s $REF $I/later || li=missing
cmp -s $REF $J/later || lj=missing
bug= odd=
if [ $ni = 0 ] && [ $li = there ] && [ ! -e $I/f ]; then
	:
elif [ $ni -gt 0 ] || [ $li = missing ]; then
	bug="$bug imm: rm of f rejected ($([ $ni -gt 0 ] && why $P/imm || echo 'no replay error logged')), f $([ -e $I/f ] && echo 'is back' || echo 'is gone'), later $li;"
else
	odd="$odd imm: replay completed but f is back;"
fi
if [ $nj = 0 ] && [ $lj = there ] && [ -e $J/d/m ] && [ ! -e $J/m ]; then
	:
elif [ $nj -gt 0 ] || [ $lj = missing ]; then
	bug="$bug proj: mv of m into d rejected ($([ $nj -gt 0 ] && why $P/proj || echo 'no replay error logged')), m $([ -e $J/m ] && echo 'is outside d' || echo 'is in d'), later $lj;"
else
	odd="$odd proj: replay completed but m is not in d;"
fi
x zpool export $P
echo
if [ -n "$odd" ]; then
	echo "RESULT ERROR: unexpected state after replay:${odd%;}"
	exit 2
elif [ -n "$bug" ]; then
	echo "RESULT BUG: ZIL replay stopped and dropped the rest of the log:${bug%;}"
else
	echo "RESULT OK: ZIL replay applied the rm of a file made mutable (imm) and the mv into a directory whose project inheritance was cleared (proj); both later files survived"
fi
