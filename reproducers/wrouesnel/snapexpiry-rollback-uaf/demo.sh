#!/bin/bash
# demo.sh -- master: the .zfs snapshot expiry task reads a freed objset
# (KASAN slab-use-after-free in dmu_objset_spa <- zfsctl_snapshot_sb_atime_cb)
# when it runs while `zfs rollback` swaps the objset of a mounted dataset.
#
# Found by the openzfs/zfs#20239 KASAN soak (wrouesnel/issue20239-arc-prune-
# kasan-master).  Since the snapshot automount rewrite (e8e3076927,
# openzfs/zfs#18847), each automounted snapshot's expiry task
# (zfsctl_snapshot_timer_task -> zfsctl_snapshot_invalidate) walks every
# ZFS superblock with iterate_supers_type() and reads zfsvfs->z_os of each
# (dmu_objset_spa(), dmu_objset_id()) without zfs_enter().  A rollback of a
# mounted dataset frees that objset in syncing context
# (dsl_dataset_clone_swap_sync_impl) while the dataset is suspended, and
# zfs_resume_fs() installs the new one only afterwards, so a walk in that
# window reads freed memory.
#
# The demo makes the window busy: zfs_expire_snapshot=1, SNAPS automounted
# snapshots of tank/a kept in use (so their expiry tasks rearm every second
# and keep walking the superblocks), and a loop of `zfs rollback` of a
# mounted tank/b with a writer in it, for DURATION seconds.  On the KASAN
# kernel (target debian13kasan) the read is reported:
#   -> "RESULT BUG: ..." with the KASAN report (allocated by zfs_domount,
#      freed by dsl_dataset_rollback_sync, read by spl_delay_taskq);
#   -> "RESULT OK: ..." if DURATION passes without a report (the fix:
#      the walk skips non-snapshot superblocks and reads a snapshot's z_os
#      under the teardown lock).
# Settings (podman run -e NAME=VALUE): DURATION=300 SNAPS=8.  Run as root:
#   /demo/demo.sh
set -u
eval "$(/demo/bin/zr env 2>/dev/null)"
DURATION=${DURATION:-300}; SNAPS=${SNAPS:-8}
W=/var/tmp/sx; mkdir -p $W
read -r -a V <<< "${DEMO_DISKS:-}"
[ ${#V[@]} -ge 1 ] || { truncate -s 2G $W/tank.img; V=($W/tank.img); }
PAT='BUG: KASAN|BUG: KFENCE|BUG: unable to handle|general protection fault|Oops|PANIC at|VERIFY[0-9]*\('
found() { dmesg | grep -qE "$PAT"; }
run() { echo "# $*"; eval "$@"; }
step() { echo; echo "== $*"; }
report() {
	local n first
	n=$(dmesg | grep -nE "$PAT" | head -1 | cut -d: -f1)
	first=$(dmesg | sed -n "${n}p" | sed 's/^\[[^]]*\] //')
	echo; echo "== kernel log from the first report"
	dmesg | tail -n +"$(( n > 2 ? n - 2 : 1 ))" | head -110
	echo; echo "rollbacks: $rb in $(( $(date +%s) - T0 )) s"
	echo "RESULT BUG: $first"
	exit 1
}

echo "build: ${DEMO_BUILD:-?} $(cat /etc/zfshunt-build 2>/dev/null)"
echo "kernel: $(uname -r)  zfs: $(cat /sys/module/zfs/version 2>/dev/null)"
dmesg | grep -m1 'KernelAddressSanitizer' || echo "(no KASAN in this kernel: the read goes unreported)"
step "pool, tank/a with $SNAPS snapshots, tank/b to roll back"
zpool destroy -f tank 2>/dev/null
run "zpool create -f -o cachefile=none tank ${V[0]}" || { echo "RESULT ERROR: zpool create"; exit 2; }
run "zfs create tank/a" && run "zfs create tank/b"
for i in $(seq 1 "$SNAPS"); do echo "$i" >/tank/a/f; zfs snapshot "tank/a@s$i"; done
dd if=/dev/urandom of=/tank/b/base bs=1M count=8 status=none
run "zfs snapshot tank/b@r"
run "echo 1 > /sys/module/zfs/parameters/zfs_expire_snapshot"

step "automount the snapshots and keep them in use; roll tank/b back in a loop for $DURATION s"
for i in $(seq 1 "$SNAPS"); do cat "/tank/a/.zfs/snapshot/s$i/f" >/dev/null; done
mount | grep -c '/tank/a/.zfs/snapshot/' | sed 's/^/   automounted snapshots: /'
( while :; do for i in $(seq 1 "$SNAPS"); do cat "/tank/a/.zfs/snapshot/s$i/f" >/dev/null 2>&1; done; sleep 0.3; done ) & U=$!
# the writer reopens its file through /dev/fd: no lookups in tank/b, whose
# own lookup path (zpl_lookup) has a separate unlocked z_os read
( exec 3<>/tank/b/base; while :; do dd if=/dev/zero of=/dev/fd/3 bs=128k count=16 conv=notrunc status=none 2>/dev/null; done ) & B=$!
T0=$(date +%s) rb=0
while [ $(( $(date +%s) - T0 )) -lt "$DURATION" ]; do
	zfs rollback tank/b@r 2>/dev/null && rb=$((rb + 1))
	found && { kill $U $B 2>/dev/null; report; }
	[ $(( rb % 100 )) = 0 ] && [ $rb -gt 0 ] && echo "   $rb rollbacks, $(( $(date +%s) - T0 )) s"
done
kill $U $B 2>/dev/null; wait 2>/dev/null
found && report
step "end state"
run "echo 300 > /sys/module/zfs/parameters/zfs_expire_snapshot"
run "zpool status -x tank"
zpool export tank 2>/dev/null || zpool export -f tank
echo "RESULT OK: no KASAN report in $rb rollbacks, $(( $(date +%s) - T0 )) s"
