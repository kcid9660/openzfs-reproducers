#!/bin/bash
# demo.sh -- openzfs/zfs#20331 (@pirate), "ZPL: amortize first-block growth
# on small appends".  A file that is still one block grows that block on
# every append that passes its end (each growth copies the block).  The PR
# rounds the new size up (a step of 1/16 of it, at least 1K), so a file
# built by small appends regrows its block far less often.
#
# The demo, recordsize=128K, compression=off:
#   1. 130 appends of 512 bytes (66560 bytes), with the block size after
#      every append (fstat st_blksize = the ZFS data block size): how many
#      times the block was regrown, and the final block size;
#   2. the same bytes copied in one write: its block size and the space
#      both files allocate (du, zdb);
#   3. dedup=on: the appended file and a one-write copy of it; dedupratio.
#
# RESULT BUG (master): the block is regrown on (almost) every append.
# RESULT OK  (PR):     at most 60% as many regrowths (each one to a size
#                      rounded up, so fewer bytes are copied).  Both builds print the space and
#                      dedup numbers (the PR's side effects: a padded block
#                      on compression=off, no dedup match with a one-write copy).
set -u
. /etc/demo-env 2>/dev/null
P=r20331
D=${DEMO_DISK:?}
x() { echo "# $*"; "$@"; }
echo "=== openzfs/zfs#20331: first-block growth on small appends ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null))"
zpool destroy $P 2>/dev/null
x zpool create -f $P $D || { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs create -o recordsize=128K -o compression=off $P/a
echo
echo "== 1. 130 appends of 512 bytes"
echo "# /demo/appender /$P/a/appended 130 512"
/demo/appender /$P/a/appended 130 512 | tee /tmp/app.txt
eval "$(grep '^APPENDS=' /tmp/app.txt)"
echo
echo "== 2. the same bytes in one write"
x dd if=/$P/a/appended of=/$P/a/onewrite bs=1M status=none
x cmp /$P/a/appended /$P/a/onewrite && echo "    identical contents"
x zpool sync $P
for f in appended onewrite; do
	ino=$(stat -c %i /$P/a/$f)
	dblk=$(zdb -dddd $P/a $ino | awk '$1==ino {print $4}' ino=$ino)
	printf '    %-9s size %6s  block size (stat) %6s  zdb dblk %6s  allocated (st_blocks x 512) %6s\n' $f \
	    $(stat -c %s /$P/a/$f) $(stat -c %o /$P/a/$f) "$dblk" $(( $(stat -c %b /$P/a/$f) * 512 ))
done
echo "# zdb -dddd $P/a $(stat -c %i /$P/a/appended)"
zdb -dddd $P/a $(stat -c %i /$P/a/appended) | sed -n '/Object/,/dnode maxblkid/p' | sed 's/^/    /' | head -12
du_app=$(( $(stat -c %b /$P/a/appended) * 512 )) du_one=$(( $(stat -c %b /$P/a/onewrite) * 512 ))
echo
echo "== 3. dedup=on, compression=off: the appended file and a one-write copy"
x zfs create -o recordsize=128K -o compression=off -o dedup=on $P/d
x /demo/appender /$P/d/appended 130 512 >/dev/null
x dd if=/$P/d/appended of=/$P/d/onewrite bs=1M status=none
x zpool sync $P
printf '    appended block size %s, one-write copy block size %s\n' $(stat -c %o /$P/d/appended) $(stat -c %o /$P/d/onewrite)
x zpool get -H -o name,property,value dedupratio $P
ratio=$(zpool get -H -o value dedupratio $P)
x zpool status -v $P
x zfs list -o name,used,referenced,recordsize,compression,dedup -r $P
x zpool export $P
side="appended file: block $BLKSZ, $du_app bytes allocated vs $du_one for a one-write copy; dedup with a one-write copy: dedupratio $ratio"
if [ "$REGROWN" -ge $((APPENDS * 9 / 10)) ]; then
	echo "RESULT BUG: first block regrown on $REGROWN of $APPENDS small appends, $COPIED bytes of old blocks ($side)"
elif [ "$REGROWN" -le $((APPENDS * 6 / 10)) ]; then
	echo "RESULT OK: first block regrown $REGROWN times in $APPENDS small appends, $COPIED bytes of old blocks ($side)"
else
	echo "RESULT ERROR: $REGROWN regrowths in $APPENDS appends ($side)"; exit 2
fi
