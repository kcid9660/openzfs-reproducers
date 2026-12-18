#!/bin/bash
# demo.sh -- wrouesnel/fix-zpl-lookup-teardown-r1219: Linux zpl_lookup() reads
# zfsvfs->z_os before taking the teardown lock, so it can race a rollback or
# receive that replaces it.
#
# `zfs rollback` (or an online `zfs recv -F`) of a mounted filesystem is an
# administrator operation that suspends the filesystem (zfs_suspend_fs():
# the teardown locks are held for writing), swaps in the rolled-back objset
# in syncing context, and installs the new one in zfsvfs->z_os only when the
# filesystem resumes (zfs_resume_fs()).  Since 20232ecfaa3 (longname, 2.3.0)
# zpl_lookup() calls dmu_objset_ds(zfsvfs->z_os) on entry, and for a name of
# 256 bytes or more with longname=off passes that dataset to
# dsl_dataset_feature_is_active(), all before zpl_enter().  A lookup in the
# window between the swap and the resume reads the old objset.
#
# The window is held open with the injection point rollback:suspended (in
# zfs_ioc_rollback(), between dsl_dataset_rollback() and zfs_resume_fs();
# debug builds only):  `zinject -q -n rollback:suspended -A pause POOL`
# pauses the rollback there, and `zinject -c ID` lets it go on.  On a kernel
# without KASAN the demo uses `-A poison -D 60000` instead, which also
# clears zfsvfs->z_os for the pause, so that a read of it faults.  While it is
# paused the demo looks up four names in the filesystem (a missing name, a
# short one, an existing 300-byte one, and a create of a new 300-byte one),
# then lets the rollback finish.  The same steps as the branch's ZTS test
# zfs_rollback_suspended_lookup.
#
# The read is reported by a KASAN kernel (target debian13kasan):
#   repro (the injection point and the test, without the fix):
#     KASAN reports a slab-use-after-free in dmu_objset_ds() (or
#     dsl_dataset_feature_is_active()) from zpl_lookup(), on this debug
#     build with the point -> "RESULT BUG: kernel report while ..."
#   fixed (zpl_lookup() reads z_os after zpl_enter()):
#     no kernel report; the rollback succeeds, the names resolve as before,
#     and the long name still can't be created -> "RESULT OK"
# zpool status -v is shown at each step.  Run as root: /demo/demo.sh
set -u
P=demo416 POINT=rollback:suspended
FS=$P/fs MNT=/var/tmp/demo416/fs SNAP=$P/fs@s W=/var/tmp/demo416/w
LONG=$(printf 'l%.0s' $(seq 300))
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
cleanup() { [ -z "$HID" ] || zinject -c "$HID" >/dev/null 2>&1; }
trap cleanup EXIT
klog0=0
kmark() { klog0=$(dmesg | wc -l); }
ksince() { dmesg | tail -n +"$((klog0 + 1))"; }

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

step "pool $P, $FS with a short name and a 300-byte name (longname=on), snapshot, then longname=off"
zpool destroy -f $P 2>/dev/null
mkdir -p $W; rm -f $W/*
V=${DEMO_DISK:-}; [ -n "$V" ] || { truncate -s 1G /var/tmp/demo416/vdev; V=/var/tmp/demo416/vdev; }
run "zpool create -f -o cachefile=none -O mountpoint=none $P $V" || { echo "RESULT ERROR: zpool create"; exit 2; }
run "zfs create -o longname=on -o mountpoint=$MNT $FS" || { echo "RESULT ERROR: zfs create"; exit 2; }
echo short >$MNT/short; echo long >"$MNT/$LONG"
echo "   $MNT: short, and l{300} (a 300-byte name of l; shown as l{300} below)"
run "zfs snapshot $SNAP"
run "zfs set longname=off $FS"
run "zpool sync $P"
st
run "echo 2 > /proc/sys/vm/drop_caches"	# drop the dentries, so the lookups reach ZFS

step "pause the rollback of the mounted $FS at $POINT"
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

step "look up names in $MNT while the rollback is paused"
bg() {	# bg TAG CMD...: run in the background, status in $W/TAG
	local tag=$1; shift
	echo "# $* &" | sed "s/$LONG/l{300}/"
	("$@" >/dev/null 2>$W/$tag.err; echo $? >$W/$tag) &
}
bg missing stat $MNT/missing
bg short stat $MNT/short
bg long stat "$MNT/$LONG"
bg create touch "$MNT/${LONG}x"
sleep 2
kill -0 $RB 2>/dev/null || { echo "RESULT ERROR: the rollback did not stay paused"; exit 2; }

step "let the rollback go on"
echo "# zinject -c $HID"
zinject -c "$HID" >/dev/null; HID=
wait $RB; rbrc=$?
echo "   zfs rollback exit $rbrc $(cat $W/rollback.err)"
for t in missing short long create; do
	for i in $(seq 100); do [ -s $W/$t ] && break; sleep 0.2; done
	echo "   $t: $( [ -s $W/$t ] && echo "exit $(cat $W/$t) $(cat $W/$t.err)" || echo "still blocked")" | sed "s/$LONG/l{300}/"
done

rep=$(ksince | grep -E "$PAT")
if [ -n "$rep" ]; then
	step "kernel log since the rollback was paused (debug build, injection point $POINT)"
	ksince | grep -v -E '^\s*$' | head -n 70
	st
	echo
	echo "RESULT BUG: kernel report while the rollback was paused at $POINT: $(echo "$rep" | head -1 | sed 's/^\[[^]]*\] //')"
	exit 1
fi

step "after the rollback"
bad=0
chk() { if eval "$2"; then echo "   ok $1"; else echo "   !! $1"; bad=$((bad + 1)); fi; }
chk "zfs rollback succeeded" '[ "$rbrc" = 0 ]'
for t in missing short long create; do chk "$t lookup finished" "[ -s $W/$t ]"; done
chk "the long create failed: File name too long" 'grep -q "File name too long" $W/create.err'
chk "missing is missing" "! stat $MNT/missing >/dev/null 2>&1"
chk "short reads 'short'" '[ "$(cat $MNT/short)" = short ]'
chk "the 300-byte name reads 'long'" '[ "$(cat "$MNT/$LONG")" = long ]'
chk "a new 300-byte name still can't be created (longname=off)" '! touch "$MNT/${LONG}x" 2>/dev/null'
st
run "zpool export $P"
echo
if [ $bad -gt 0 ]; then
	echo "RESULT BUG: $bad of the expected outcomes did not hold"; exit 1
fi
echo "RESULT OK: no kernel report; lookups during the paused rollback, then every name resolves as before"
