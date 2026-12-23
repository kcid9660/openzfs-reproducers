#!/bin/bash
# demo.sh -- a pool whose disk appears late in the boot (openzfs/zfs#18486).
#
# Two pools: "tank" on a disk that is there from the start, and "late" on one
# that the host plugs in about 20 s after the VM starts (host.sh).  Both have
# an /etc/zfs/zfs-list.cache file, written by this build's own ZED.
#
# The import units of master run once, early.  With zfs-import@.service each
# pool's import waits for the pool's own disks.
#
# RESULT BUG if "late" isn't imported and mounted on a boot;
# RESULT OK if both pools are, on every boot.
set -u
. /etc/demo-env
. /usr/lib/zfs-repro/boot.sh	# boot_report, reboot_now, list_cache
BOOTS=3 R=/root/results ID=/dev/disk/by-id/virtio-zfsdemo-run
phase=$(zr phase)
if [ "$phase" = 0 ]; then
	echo "=== a late disk, $DEMO_BUILD build: $(head -1 /etc/zfshunt-build)"
	rm -f $R
	n=0; for p in tank late; do
		echo "# zpool create -f $p ${ID}$n-part1; zfs create $p/data"
		zpool create -f $p ${ID}$n-part1 && zfs create $p/data && echo ok >/$p/data/marker || { echo "RESULT ERROR: zpool create"; exit 2; }
		n=$((n + 1))
	done
	zpool status -v
	list_cache tank late
	zr phase 1; reboot_now
fi
echo "=== boot $phase of $BOOTS, $DEMO_BUILD build: $(head -1 /etc/zfshunt-build)"
# the console comes after multi-user.target: on master that is before the disk
for ((i = 0; i < 60; i++)); do [ -e ${ID}1-part1 ] && break; sleep 1; done
echo "# the late disk is here: $(ls -l ${ID}1-part1 2>&1 | sed 's/.* \(\/dev\)/\1/'), $(cut -d. -f1 /proc/uptime) s after the start"
sleep 5
boot_report zfs-import-cache.service zfs-import@tank.service zfs-import@late.service tank.mount late.mount
s=; for p in tank late; do
	if [ "$(cat /$p/data/marker 2>/dev/null)" = ok ]; then s="$s $p=mounted"; else s="$s $p=MISSING"; fi
done
echo "# boot $phase:$s"; echo "$s" >>$R
if [ "$phase" -lt $BOOTS ]; then
	# a pool missed once also drops out of zpool.cache: put it back, so
	# that every boot starts from the same state
	zpool list late >/dev/null 2>&1 || { echo "# zpool import -d /dev/disk/by-id late (by hand, for the next boot)"; zpool import -d /dev/disk/by-id late; zfs mount -a; }
	zr phase $((phase + 1)); reboot_now
fi
zr phase 0
bad=$(grep -c 'late=MISSING' $R) t=$(grep -c 'tank=MISSING' $R)
echo
if [ "$t" != 0 ]; then echo "RESULT ERROR: tank, whose disk is not late, was missing on $t of $BOOTS boots"
elif [ "$bad" = 0 ]; then echo "RESULT OK: the late pool was imported and mounted on $BOOTS of $BOOTS boots"
else echo "RESULT BUG: the late pool was missing on $bad of $BOOTS boots"; fi
