#!/bin/bash
# demo.sh -- openzfs/zfs#20088 / #20330 (@kiruba94): sa_setup() sets
# os->os_sa before it has read the SA registry and layouts, and its failure
# path frees it while another caller is waiting on its sa_lock.  Two
# concurrent `zfs userspace` calls on an unmounted filesystem, whose SA
# reads fail, then oops (NULL dereference at 0x28, or a fault in the freed
# sa_os_t).
#
# Steps (as phase A of the PR's userspace_sa_setup_race test):
#   1. a pool with embedded_data disabled (so the SA master node is a real
#      block that zinject can fail), a filesystem with a file owned by uid
#      1001; export, import -N (unmounted, SA not set up)
#   2. zinject: delay every read by 50 ms, and fail reads of the SA master
#      node with EIO
#   3. 5 rounds of 16 concurrent `zfs userspace`: every call must fail with
#      "I/O error"
#   4. clear the injection: `zfs userspace` must list uid 1001, the
#      filesystem must mount and show its file, the pool must export
# Builds:
#   repro: master (the PR's base) -> a kernel oops in sa_setup() in step 3,
#          the VM panics (PANIC)
#   fixed: the PR head -> every call fails cleanly, then everything works,
#          "RESULT OK"
set -u
. /etc/demo-env 2>/dev/null
P=sarace
DISK=${DEMO_DISK:-/dev/vdd1}
T=/var/tmp/sarace; mkdir -p $T
x() { echo "# $*"; "$@"; }
status() { echo "# zpool status -v $P"; zpool status -v $P; }
bad=0
# An oops leaves the guest wedged (the oopsed caller holds os_user_ptr_lock,
# the others wait on it), so turn it into a panic the launcher reports.
echo 1 > /proc/sys/kernel/panic_on_oops

echo "=== openzfs/zfs#20088: concurrent sa_setup() failures ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null))"
zinject -c all >/dev/null 2>&1
zpool destroy -f $P 2>/dev/null
echo; echo "----- 1. pool (embedded_data disabled), a filesystem with a file owned by uid 1001; export, import -N"
x zpool create -f -o feature@embedded_data=disabled $P "$DISK" || { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs create $P/fs || { echo "RESULT ERROR: zfs create failed"; exit 2; }
x dd if=/dev/zero of=/$P/fs/file bs=128k count=8 status=none
x chown 1001:1001 /$P/fs/file
x zfs userspace -H $P/fs
x zpool export $P
x zpool import -N -d "$(dirname "$DISK")" $P || { echo "RESULT ERROR: zpool import failed"; exit 2; }
x zfs get -H -o value mounted $P/fs
os=$(zfs get -H -o value objsetid $P/fs)
sa=$(zdb -dddd $P/fs 1 | awk '/SA_ATTRS =/{print $3}')
echo "objset $os, SA master node object $sa"
[ -n "$os" ] && [ -n "$sa" ] || { echo "RESULT ERROR: could not find the SA master node"; exit 2; }

echo; echo "----- 2. delay reads 50 ms, fail reads of the SA master node with EIO"
x zinject -d "$DISK" -D 50:1 -T read $P >/dev/null
x zinject -b "$(printf '%x:%x:0:0' "$os" "$sa")" -e io -a $P >/dev/null

echo; echo "----- 3. 5 rounds of 16 concurrent 'zfs userspace $P/fs': each must fail with 'I/O error'"
for r in 1 2 3 4 5; do
	pids=
	for i in $(seq 16); do
		zfs userspace -H $P/fs >$T/out.$i 2>&1 & pids="$pids $!"
	done
	ok=0 eio=0 other=0
	i=0
	for p in $pids; do
		i=$((i + 1))
		wait $p; rc=$?
		if [ $rc -eq 0 ]; then ok=$((ok + 1))
		elif grep -q 'I/O error' $T/out.$i; then eio=$((eio + 1))
		else other=$((other + 1)); echo "   call $i: rc=$rc $(head -c 200 $T/out.$i)"
		fi
	done
	echo "   round $r: $eio failed with I/O error, $ok succeeded, $other other"
	[ $eio -eq 16 ] || bad=$((bad + 1))
done

echo; echo "----- 4. clear the injection: userspace, mount, export must work"
x zinject -c all >/dev/null
echo "# zfs userspace -H $P/fs"
out=$(zfs userspace -H $P/fs 2>&1); rc=$?; echo "$out"
{ [ $rc -eq 0 ] && grep -q 1001 <<<"$out"; } || { echo "   (expected uid 1001 listed)"; bad=$((bad + 1)); }
x zfs mount $P/fs || bad=$((bad + 1))
x ls -ln /$P/fs || bad=$((bad + 1))
x zfs unmount $P/fs || bad=$((bad + 1))
echo; echo "----- end state"
status
x zpool export $P || bad=$((bad + 1))
if [ $bad -eq 0 ]; then
	echo "RESULT OK: every concurrent 'zfs userspace' failed cleanly with I/O error while the SA reads failed; afterwards userspace, mount and export work"
else
	echo "RESULT BUG: $bad check(s) failed (see above)"
fi
