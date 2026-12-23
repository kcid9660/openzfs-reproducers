#!/bin/bash
# demo.sh -- a pool name with a "-" and zfs-import@.service (openzfs/zfs#18486).
#
# systemd unit names escape "-" as "\x2d", so the generator makes
# zfs-import@data\x2dpool.service for the pool "data-pool".  The unit passes
# %i, the escaped name, to zpool; %I is the name itself.
#
# RESULT BUG if data-pool isn't imported and mounted after a reboot;
# RESULT OK if it is, on every boot.
set -u
. /etc/demo-env
. /usr/lib/zfs-repro/boot.sh	# boot_report, reboot_now, list_cache
P=data-pool BOOTS=3 R=/root/results
phase=$(zr phase)
if [ "$phase" = 0 ]; then
	echo "=== a pool named $P, $DEMO_BUILD build: $(head -1 /etc/zfshunt-build)"
	[ "$DEMO_BUILD" = fixed ] && echo "    plus /demo/suggested.patch in its units"
	grep ^ExecStart /usr/lib/systemd/system/zfs-import@.service
	rm -f $R; D=/dev/disk/by-id/virtio-zfsdemo-run0-part1
	echo "# zpool create -f $P $D; zfs create $P/data"
	zpool create -f $P $D && zfs create $P/data && echo ok >/$P/data/marker || { echo "RESULT ERROR: zpool create"; exit 2; }
	zpool status -v
	list_cache $P
	zr phase 1; reboot_now
fi
echo "=== boot $phase of $BOOTS, $DEMO_BUILD build: $(head -1 /etc/zfshunt-build)"
boot_report zfs-import-cache.service 'zfs-import@data\x2dpool.service' 'data\x2dpool.mount'
if [ "$(cat /$P/data/marker 2>/dev/null)" = ok ]; then s=mounted; else s=MISSING; fi
echo "# boot $phase: $P $s"; echo $s >>$R
if [ "$phase" -lt $BOOTS ]; then zr phase $((phase + 1)); reboot_now; fi
zr phase 0
bad=$(grep -c MISSING $R)
echo
if [ "$bad" = 0 ]; then echo "RESULT OK: $P was imported and mounted on $BOOTS of $BOOTS boots"
else echo "RESULT BUG: $P was missing on $bad of $BOOTS boots (zpool got the escaped name)"; fi
