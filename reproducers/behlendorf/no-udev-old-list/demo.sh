#!/bin/bash
# demo.sh -- a zfs-list.cache written before openzfs/zfs#18486, after an upgrade.
#
# #18486 adds a block with the pool's disks to /etc/zfs/zfs-list.cache/POOL.
# A file from before has no such block until ZED next rewrites it, so the
# first boot after an upgrade reads the old format.  The demo makes one by
# cutting the block off; everything else is this build's.
#
# RESULT BUG if the pool isn't imported and mounted after a reboot;
# RESULT OK if it is, on every boot.
set -u
. /etc/demo-env
. /usr/lib/zfs-repro/boot.sh	# boot_report, reboot_now, list_cache
P=tank BOOTS=3 R=/root/results L=/etc/zfs/zfs-list.cache/tank
phase=$(zr phase)
if [ "$phase" = 0 ]; then
	echo "=== zfs-list.cache in the old format, $DEMO_BUILD build: $(head -1 /etc/zfshunt-build)"
	rm -f $R; D=/dev/disk/by-id/virtio-zfsdemo-run0-part1
	echo "# zpool create -f $P $D; zfs create $P/data"
	zpool create -f $P $D && zfs create $P/data && echo ok >/$P/data/marker || { echo "RESULT ERROR: zpool create"; exit 2; }
	zpool status -v
	list_cache $P
	systemctl stop zfs-zed.service
	sed -i '/^$/,$d' $L; cp $L /root/old-list
	echo "# as an older version wrote it:"; cut -f1-3 $L | sed 's/^/    /'
	zr phase 1; reboot_now
fi
echo "=== boot $phase of $BOOTS, $DEMO_BUILD build: $(head -1 /etc/zfshunt-build)"
boot_report zfs-import-cache.service zfs-import@tank.service tank.mount
if [ "$(cat /$P/data/marker 2>/dev/null)" = ok ]; then s=mounted; else s=MISSING; fi
echo "# boot $phase: $P $s"; echo $s >>$R
if [ "$phase" -lt $BOOTS ]; then
	systemctl stop zfs-zed.service; cp /root/old-list $L	# every boot reads the old file
	zr phase $((phase + 1)); reboot_now
fi
zr phase 0
bad=$(grep -c MISSING $R)
echo
if [ "$bad" = 0 ]; then echo "RESULT OK: $P was imported and mounted on $BOOTS of $BOOTS boots"
else echo "RESULT BUG: $P was missing on $bad of $BOOTS boots (no device dependencies, so zfs-import@$P was skipped before the module was loaded)"; fi
