#!/bin/bash
# demo.sh -- openzfs/zfs#20345 (@pirate), "Linux: remember the last
# end-of-directory cookie".  After getdents64() has returned a directory's
# last entries, the caller asks again and gets 0 (EOF).  On master that
# second call reopens the ZAP and runs a cursor to find nothing; with the
# PR, zfs_readdir() remembers the EOF cookie and returns at once.
#
# The ZAP work is counted with kprobes (tracefs kprobe_profile) on
# zfs_readdir (every getdents64 that reaches ZFS), zap_cursor_init (a read
# from offset 0), zap_cursor_init_serialized (a read from a saved cookie)
# and zap_cursor_retrieve (the cursor work):
#   1. list 2000 one-entry directories (each read to EOF: 2 calls each);
#   2. 1000 more getdents64 calls at one directory's EOF cookie.
# Then the correctness case from the review: a directory with two names,
# the last one removed, read to EOF (cookie E), then a rollback that brings
# the name back: a read from E must return it (zfs_rezget() clears the
# saved cookie).
#
# RESULT BUG (master): the EOF calls still run a ZAP cursor.
# RESULT OK  (PR):     the EOF calls run no ZAP cursor, and the rollback
#                      case returns the name.  A missed rollback name is
#                      RESULT BUG on either build.
set -u
. /etc/demo-env 2>/dev/null
P=r20345
D=${DEMO_DISK:?}
N=2000 REPS=1000
x() { echo "# $*"; "$@"; }
echo "=== openzfs/zfs#20345: getdents64 at end of directory ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null))"
TR=/sys/kernel/tracing
[ -d $TR/events ] || mount -t tracefs nodev $TR 2>/dev/null
[ -f $TR/kprobe_events ] || { echo "RESULT ERROR: no tracefs kprobe_events in this kernel"; exit 2; }
echo 0 > $TR/tracing_on
PROBES="zfs_readdir zap_cursor_init zap_cursor_init_serialized zap_cursor_retrieve"
for f in $PROBES; do
	echo "p:zr_$f $f" >> $TR/kprobe_events 2>/dev/null ||
	    { echo "RESULT ERROR: cannot place a kprobe on $f"; exit 2; }
done
echo 1 > $TR/events/kprobes/enable
hits() { awk -v p="zr_$1" '$1==p {print $2}' $TR/kprobe_profile; }
snap() { for f in $PROBES; do eval "h_$f=$(hits $f)"; done; }
delta() { local v; eval "v=\$h_$1"; echo $(( $(hits $1) - v )); }
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none $P $D || { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs create $P/fs
echo "# mkdir /$P/fs/dirs/d0 .. d$((N-1)), one empty file in each"
mkdir -p /$P/fs/dirs
for i in $(seq 0 $((N-1))); do mkdir /$P/fs/dirs/d$i; : > /$P/fs/dirs/d$i/f; done
x zpool sync $P
/demo/rdeof list /$P/fs/dirs $N >/dev/null	# warm the cache
echo
echo "== 1. list $N one-entry directories, each read to EOF"
snap
echo "# /demo/rdeof list /$P/fs/dirs $N"
/demo/rdeof list /$P/fs/dirs $N | sed 's/^/    /'
r1=$(delta zfs_readdir) i1=$(delta zap_cursor_init_serialized) c1=$(delta zap_cursor_retrieve)
printf '    zfs_readdir %d   zap_cursor_init_serialized %d   zap_cursor_retrieve %d\n' $r1 $i1 $c1
echo
echo "== 2. $REPS getdents64 calls at the EOF cookie of /$P/fs/dirs/d0"
echo "   (the counts also include the one read from offset 0 to EOF that finds the cookie)"
snap
echo "# /demo/rdeof eof /$P/fs/dirs/d0 $REPS"
/demo/rdeof eof /$P/fs/dirs/d0 $REPS | sed 's/^/    /'
r2=$(delta zfs_readdir) i2=$(delta zap_cursor_init_serialized) c2=$(delta zap_cursor_retrieve)
printf '    zfs_readdir %d   zap_cursor_init_serialized %d   zap_cursor_retrieve %d\n' $r2 $i2 $c2
echo
echo "== 3. rollback brings back a name after the EOF cookie"
mkdir /$P/fs/rb; mkdir /$P/fs/rb/a /$P/fs/rb/b
echo "# /demo/rdeof rollback /$P/fs/rb $P/fs"
/demo/rdeof rollback /$P/fs/rb $P/fs | tee /tmp/rb.txt
echo 0 > $TR/events/kprobes/enable
echo > $TR/kprobe_events
echo
echo "== summary ($DEMO_BUILD)"
printf '  %-44s %11s %15s %15s\n' "" zfs_readdir init_serialized cursor_retrieve
printf '  %-44s %11d %15d %15d\n' "1. list $N dirs ($((2*N)) getdents64)" $r1 $i1 $c1
printf '  %-44s %11d %15d %15d\n' "2. $REPS getdents64 at the EOF cookie" $r2 $i2 $c2
echo "  3. $(tail -1 /tmp/rb.txt)"
x zpool status -v $P
x zfs list -r $P
x zpool export $P
if ! grep -q '^ROLLBACK OK' /tmp/rb.txt; then
	echo "RESULT BUG: rollback: the restored name was not returned from the EOF cookie ($(tail -1 /tmp/rb.txt))"
elif [ "$r2" -lt "$REPS" ]; then
	echo "RESULT ERROR: only $r2 of $REPS EOF calls reached zfs_readdir"; exit 2
elif [ "$i2" -ge "$REPS" ]; then
	echo "RESULT BUG: every getdents64 at EOF reruns a ZAP cursor: $REPS EOF calls -> $i2 zap_cursor_init_serialized, $c2 zap_cursor_retrieve (listing: $i1 serialized inits for $N EOF calls); rollback case OK"
elif [ "$i2" -eq 0 ] && [ "$c2" -le 2 ]; then
	echo "RESULT OK: getdents64 at EOF served from the saved cookie: $REPS EOF calls -> 0 zap_cursor_init_serialized, $c2 zap_cursor_retrieve (the first read to EOF) (listing: $i1 serialized inits for $N EOF calls); rollback case OK"
else
	echo "RESULT ERROR: partial: $REPS EOF calls -> $i2 inits, $c2 retrieves"; exit 2
fi
