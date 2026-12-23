#!/bin/bash
# demo.sh -- zfs-import@POOL.service and zfs-import-cache.service both import
# the pool, and nothing orders them (openzfs/zfs#18486).
#
# The module is loaded early (a "zfs" line in /etc/modules-load.d), so
# zfs-import-cache isn't skipped.  When both units run at once, one finds
# "no such pool", the other imports it, and the first one's "zpool import"
# has nothing left to import and exits 1.
#
# It reboots up to 10 times and stops at the first failure.  RESULT BUG if
# zfs-import@tank.service failed on a boot (the pool itself is imported);
# RESULT OK if it never did.
set -u
. /etc/demo-env
. /usr/lib/zfs-repro/boot.sh	# boot_report, reboot_now, list_cache
P=tank BOOTS=10 R=/root/results
phase=$(zr phase)
if [ "$phase" = 0 ]; then
	echo "=== two importers, $DEMO_BUILD build: $(head -1 /etc/zfshunt-build)"
	[ "$DEMO_BUILD" = fixed ] && echo "    plus /demo/suggested.patch in its units"
	grep ^ExecStart /usr/lib/systemd/system/zfs-import@.service
	rm -f $R; D=/dev/disk/by-id/virtio-zfsdemo-run0-part1
	echo "# zpool create -f $P $D; zfs create $P/data"
	zpool create -f $P $D && zfs create $P/data && echo ok >/$P/data/marker || { echo "RESULT ERROR: zpool create"; exit 2; }
	zpool status -v
	list_cache $P
	echo "# echo zfs >/etc/modules-load.d/local.conf"; echo zfs >/etc/modules-load.d/local.conf
	zr phase 1; reboot_now
fi
echo "=== boot $phase of at most $BOOTS, $DEMO_BUILD build: $(head -1 /etc/zfshunt-build)"
boot_report zfs-import-cache.service zfs-import@tank.service tank.mount
if [ "$(cat /$P/data/marker 2>/dev/null)" = ok ]; then s=mounted; else s=MISSING; fi
u=$(systemctl show -p ActiveState --value zfs-import@tank.service)
# "cannot import": this boot had the race, whatever the unit made of it
journalctl -b -u zfs-import@tank.service --no-pager | grep -q 'cannot import' && race=race || race=-
echo "# boot $phase: $P $s, zfs-import@tank.service $u, $race"; echo "$s $u $race" >>$R
if [ "$u" != failed ] && [ "$phase" -lt $BOOTS ]; then zr phase $((phase + 1)); reboot_now; fi
zr phase 0
n=$(wc -l <$R) r=$(grep -c 'race$' $R)
echo
if grep -q MISSING $R; then echo "RESULT ERROR: the pool was missing on a boot"
elif [ "$u" = failed ]; then echo "RESULT BUG: zfs-import@tank.service failed on boot $n although the pool is imported and mounted; the system is degraded"
else echo "RESULT OK: zfs-import@tank.service succeeded on $n of $n boots, $r of them with the race"; fi
