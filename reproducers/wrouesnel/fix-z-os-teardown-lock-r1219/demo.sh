#!/bin/bash
# demo.sh -- wrouesnel/fix-z-os-teardown-lock-r1219: zfs_fsync() and the Linux
# block cloning entry points (FICLONE, copy_file_range, FIDEDUPERANGE) read
# zfsvfs->z_os before taking the teardown lock, so they can race a rollback
# or receive that replaces it.
#
# `zfs rollback` (or an online `zfs recv -F`) of a mounted filesystem is an
# administrator operation that suspends the filesystem (zfs_suspend_fs():
# the teardown locks are held for writing), swaps in the rolled-back objset
# in syncing context, and installs the new one in zfsvfs->z_os only when the
# filesystem resumes (zfs_resume_fs()).  zfs_fsync() reads
# zfsvfs->z_os->os_sync, and zpl_clone_file_range_impl() /
# zpl_dedupe_file_range_impl() call spa_feature_is_enabled(
# dmu_objset_spa(zfsvfs->z_os), ...), before they take the teardown lock.
# An operation on an already open file in the window between the swap and
# the resume reads the old objset.
#
# The window is held open with the injection point rollback:suspended (in
# zfs_ioc_rollback(), between dsl_dataset_rollback() and zfs_resume_fs();
# debug builds only):  `zinject -q -n rollback:suspended -A pause POOL`
# pauses the rollback there, and `zinject -c ID` lets it go on.  On a kernel
# without KASAN the demo uses `-A poison -D 60000` instead, which also
# clears zfsvfs->z_os for the pause, so that a read of it faults.  For each
# operation the demo opens the files first (/demo/fdop), pauses a rollback,
# runs the operation on the open descriptors, then lets the rollback finish.
# The same steps as the branch's ZTS tests zfs_rollback_suspended_fsync and
# zfs_rollback_suspended_clone.
#
# The read is reported by a KASAN kernel (target debian13kasan):
#   repro (fix-zpl-lookup-teardown, the first PR: the point and the lookup
#   fix, without these fixes):
#     KASAN reports a slab-use-after-free in zfs_fsync() (and the clone
#     entry points: dmu_objset_spa(), then a general protection fault in
#     spa_version()), on this debug build with the point
#     -> "RESULT BUG: kernel report while ..."
#   fixed (the branch head: fsync and the clone checks read z_os under the
#   teardown lock):
#     no kernel report; every operation succeeds after the rollback
#     -> "RESULT OK"
# zpool status -v is shown at each step.
# Usage, as root: /demo/demo.sh [OP...]   (default: fsync clone copy dedupe)
set -u
ops=${*:-fsync clone copy dedupe}
P=demo416 POINT=rollback:suspended
FS=$P/fs MNT=/var/tmp/demo416/fs SNAP=$P/fs@s W=/var/tmp/demo416/w
PAT='BUG: KASAN|BUG: KFENCE|use-after-free|general protection fault|BUG: unable to handle|PANIC at|VERIFY'
step() { echo; echo "== $*"; }
run() { echo "# $*"; eval "$@"; }
st() {
	echo "# zpool status -v $P"
	timeout 10 zpool status -v $P 2>&1 | sed 's/^/    /'
}
field() {	# field ID POINT|ACTION|MATCH|INJECT, from the zinject listing
	zinject | awk -v id="$1" -v f="$2" '
	    $1 == "ID" && $3 == "POINT" { for (i = 1; i <= NF; i++) col[$i] = i; t = 1; next }
	    /^$/ { t = 0 }
	    t && $1 == id { print $col[f] }'
}
HID=
cleanup() { [ -z "$HID" ] || zinject -c "$HID" >/dev/null 2>&1; touch $W/go 2>/dev/null; }
trap cleanup EXIT
klog0=0
kmark() { klog0=$(dmesg | wc -l); }
ksince() { dmesg | tail -n +"$((klog0 + 1))"; }
waitfile() { local i; for i in $(seq "$((${2:-20} * 5))"); do [ -s "$1" ] && return 0; sleep 0.2; done; return 1; }

echo "build: ${DEMO_BUILD:-?}  kernel: $(uname -r)  zfs: $(cat /sys/module/zfs/version 2>/dev/null)"
# On a KASAN kernel a plain pause shows the read itself: KASAN reports the
# freed objset being read.  Elsewhere that read goes unreported, so use a
# poison handler, which clears z_os for the pause; the read then faults.
if dmesg | grep -m1 'KernelAddressSanitizer'; then
	ACTION="pause"
	echo "(KASAN kernel: zinject -A pause; KASAN reports a read of the freed objset)"
else
	ACTION="poison -D 60000"
	echo "(no KASAN in this kernel: zinject -A poison, which clears z_os for the pause, so a read of it faults)"
fi
probe=$(zinject -q -n zts:probe -e io demo_probe 2>/dev/null)
case $probe in ''|*[!0-9]*) echo "RESULT ERROR: this build has no injection points (debug build needed)"; exit 2 ;; esac
zinject -c "$probe" >/dev/null
echo 1 >/sys/module/zfs/parameters/zfs_bclone_enabled 2>/dev/null

step "pool $P, $FS with two equal 128K files a and b, snapshot"
zpool destroy -f $P 2>/dev/null
mkdir -p $W; rm -f $W/*
V=${DEMO_DISK:-}; [ -n "$V" ] || { truncate -s 1G /var/tmp/demo416/vdev; V=/var/tmp/demo416/vdev; }
run "zpool create -f -o cachefile=none -O mountpoint=none $P $V" || { echo "RESULT ERROR: zpool create"; exit 2; }
run "zfs create -o recordsize=128k -o mountpoint=$MNT $FS" || { echo "RESULT ERROR: zfs create"; exit 2; }
run "dd if=/dev/urandom of=$MNT/a bs=128k count=1 status=none"
run "cp $MNT/a $MNT/b"
run "zfs snapshot $SNAP"
run "zpool sync $P"
run "zpool get -H -o value feature@block_cloning $P"
st

bad=0 reports=
for op in $ops; do
	step "$op on open descriptors while a rollback of $FS is paused at $POINT"
	rm -f $W/go $W/$op $W/$op.ready
	echo "# /demo/fdop $op $MNT/a $MNT/b &   (opens both files now, runs $op when told)"
	/demo/fdop $op $MNT/a $MNT/b $W/go $W/$op 2>$W/$op.err &
	waitfile $W/$op.ready 20 || { echo "RESULT ERROR: fdop $op did not start: $(cat $W/$op.err)"; exit 2; }
	kmark
	HID=$(zinject -q -n $POINT -A $ACTION $P)
	case $HID in ''|*[!0-9]*) echo "RESULT ERROR: zinject -n $POINT failed: $HID"; HID=; exit 2 ;; esac
	echo "# zinject -q -n $POINT -A $ACTION $P -> handler $HID"
	echo "# zfs rollback $SNAP &"
	zfs rollback $SNAP >$W/rollback.err 2>&1 &
	RB=$!
	for i in $(seq 300); do
		n=$(field "$HID" INJECT); [ -n "$n" ] && [ "$n" -ge 1 ] && break
		kill -0 $RB 2>/dev/null || break
		sleep 0.2
	done
	[ -n "$n" ] && [ "$n" -ge 1 ] || { echo "RESULT ERROR: the rollback never reached $POINT: $(cat $W/rollback.err)"; exit 2; }
	echo "   rollback paused at $POINT ($FS suspended; z_os not yet replaced)"
	st
	echo "# touch go   ($op runs now)"
	touch $W/go
	sleep 2
	kill -0 $RB 2>/dev/null || { echo "RESULT ERROR: the rollback did not stay paused"; exit 2; }
	echo "# zinject -c $HID   (the rollback goes on)"
	zinject -c "$HID" >/dev/null; HID=
	wait $RB; rbrc=$?
	echo "   zfs rollback exit $rbrc $(cat $W/rollback.err)"
	[ "$rbrc" = 0 ] || { echo "   !! the rollback failed"; bad=$((bad + 1)); }
	if waitfile $W/$op 20; then
		echo "   $op: $(cat $W/$op)"
	else
		echo "   $op: no result (the helper was killed or is blocked) $(cat $W/$op.err)"
	fi
	rep=$(ksince | grep -E "$PAT")
	if [ -n "$rep" ]; then
		echo "   kernel log since the rollback was paused (debug build, injection point $POINT):"
		ksince | grep -v -E '^\s*$' | head -n 50 | sed 's/^/     /'
		reports="$reports${reports:+; }$op: $(echo "$rep" | head -1 | sed 's/^\[[^]]*\] //')"
	elif [ "$(cat $W/$op 2>/dev/null)" = ok ]; then
		echo "   ok $op succeeded, no kernel report"
	else
		echo "   !! $op did not succeed"; bad=$((bad + 1))
	fi
	st
done

if [ -n "$reports" ]; then
	echo
	echo "RESULT BUG: kernel report while the rollback was paused at $POINT ($reports)"
	exit 1
fi
step "end state"
run "cmp $MNT/a $MNT/b && echo '   a and b are equal'"
st
run "zpool export $P"
echo
if [ $bad -gt 0 ]; then
	echo "RESULT BUG: $bad of the expected outcomes did not hold"; exit 1
fi
echo "RESULT OK: no kernel report; $ops on open files during paused rollbacks all succeeded"
