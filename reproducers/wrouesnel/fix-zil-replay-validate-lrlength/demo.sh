#!/bin/bash
# demo.sh -- wrouesnel/fix-zil-replay-validate-lrlength (Linux).
# ZIL replay trusts lr_length from the on-disk log: a TX_WRITE record whose
# lr_length is past the end of the data it carries is replayed as it is.
# This is corrupt-log hardening: the record is made by tampering with the
# log on the slog, as the branch's ZTS test slog/slog_replay_write_length
# does (its first case, a WR_COPIED write).
#
#  1. A pool with a slog (two files), sync=always.  An 8K file of random
#     bytes is written and synced to the main pool; its checksum is noted.
#  2. The pool is frozen, and 4K of new data is written to the file at
#     offset 0 (one WR_COPIED TX_WRITE record with 4K of data), then export.
#  3. /demo/lrpatch (the ZTS test's helper, in C) changes that record's
#     lr_length on the slog from 4K to 1M, and updates the log block's
#     embedded fletcher4 checksum so the block is still valid.
#  4. Import: the log is replayed.
#
# RESULT BUG: replay accepted the record (no replay error) and the file is
#   no longer what it was before the freeze (it is 1 MiB long).
# RESULT OK: replay refused the record (`replay transaction error 22` in the
#   kernel log), the pool is healthy, and the file is as it was before the
#   freeze (8192 bytes, same checksum).
set -u
. /etc/demo-env 2>/dev/null
P=lrlen M=/var/tmp/lrlen
FS=$P/fs
x() { echo "# $*"; "$@" 2>&1; }
say() { echo; echo "=== $*"; }
status() { echo "# zpool status -v $P"; zpool status -v $P 2>&1 | sed 's/^/    /'; }
fileinfo() { echo "    /$FS/f: $(stat -c %s /$FS/f) bytes, sha256 $(sha256sum /$FS/f | cut -c1-16)..."; }
nerr() { dmesg | grep -c "replay transaction error 22, dataset $FS,"; }

echo "=== ZIL replay of a TX_WRITE whose lr_length doesn't fit its data ($DEMO_BUILD build)"
echo "    image build: $(head -1 /etc/zfshunt-build), kernel $(uname -r)"
zpool export $P 2>/dev/null
umount $M 2>/dev/null; mkdir -p $M
mke2fs -q -F -b 4096 "$DEMO_DISK" >/dev/null 2>&1 && mount -t ext4 "$DEMO_DISK" $M ||
    { echo "RESULT ERROR: no file system on $DEMO_DISK"; exit 2; }
rm -f $M/data $M/slog
dd if=/dev/zero of=$M/data bs=1M count=0 seek=256 status=none
dd if=/dev/zero of=$M/slog bs=1M count=0 seek=64 status=none

say "1. A pool with a slog; an 8K file, synced to the main pool"
x zpool create -f -o cachefile=none $P $M/data log $M/slog ||
    { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs create -o compression=off -o sync=always $FS
# start the file system's log (its header needs a txg sync), then stop
# logging while the file is set up
dd if=/dev/zero of=/$FS/sync bs=4k count=1 conv=fsync status=none
x zfs set sync=disabled $FS
x dd if=/dev/urandom of=/$FS/f bs=8k count=1 status=none
before_size=$(stat -c %s /$FS/f) before_sum=$(sha256sum /$FS/f | cut -d' ' -f1)
obj=$(stat -c %i /$FS/f)
x zpool sync $P
echo "# the file before the freeze (object $obj):"
fileinfo

say "2. Freeze the pool, log one 4K write (WR_COPIED, sync=always), export"
x zfs set sync=always $FS
x zpool freeze $P
x dd if=/dev/urandom of=/$FS/f bs=4k count=1 conv=notrunc,fsync status=none
status
x zpool export $P || { echo "RESULT ERROR: export failed"; exit 2; }
echo "# the record in the log (zdb -ivvv $FS):"
zdb -e -p $M -ivvv $FS 2>&1 | grep -A1 -E 'TX_WRITE +len' | sed 's/^/    /'

say "3. Tamper with the record on the slog: lr_length 4K -> 1M, checksum fixed up"
x /demo/lrpatch $M/slog $obj 0 $((1024 * 1024)) ||
    { echo "RESULT ERROR: lrpatch failed"; exit 2; }
echo "# the record in the log now (zdb -ivvv $FS; the block checksum is valid):"
zdb -e -p $M -ivvv $FS 2>&1 | grep -A1 -E 'TX_WRITE +len' | tee $M/zdb.txt | sed 's/^/    /'
grep -q "foid $obj, offset 0, length 100000" $M/zdb.txt ||
    { echo "RESULT ERROR: zdb doesn't show the changed record"; exit 2; }

say "4. Import: replay the log"
n0=$(nerr)
x zpool import -d $M $P || { echo "RESULT ERROR: import failed"; exit 2; }
n1=$(nerr)
echo "# replay errors for $FS in the kernel log: $n0 -> $n1"
dmesg | grep "replay transaction error" | tail -2 | sed 's/^/    /'
status
echo "# the file after replay (before the freeze it was $before_size bytes, sha256 ${before_sum:0:16}...):"
fileinfo
after_size=$(stat -c %s /$FS/f) after_sum=$(sha256sum /$FS/f | cut -d' ' -f1)
healthy=no
zpool status -x $P 2>&1 | grep -q healthy && healthy=yes
x zpool export $P

echo
if [ "$n1" -gt "$n0" ] && [ "$healthy" = yes ] &&
    [ "$after_size" = "$before_size" ] && [ "$after_sum" = "$before_sum" ]; then
	echo "RESULT OK: replay refused the TX_WRITE whose lr_length (1M) doesn't fit its 4K of data (replay transaction error 22); the pool is healthy and the file is as it was before the freeze ($after_size bytes, same checksum)"
elif [ "$n1" = "$n0" ] && [ "$after_sum" != "$before_sum" ]; then
	echo "RESULT BUG: replay accepted the TX_WRITE whose lr_length (1M) doesn't fit its 4K of data: no replay error, and the file is now $after_size bytes (it was $before_size before the freeze)"
else
	echo "RESULT ERROR: unexpected: replay errors $n0 -> $n1, healthy=$healthy, file $after_size bytes (was $before_size), checksum $([ "$after_sum" = "$before_sum" ] && echo same || echo changed)"
	exit 2
fi
