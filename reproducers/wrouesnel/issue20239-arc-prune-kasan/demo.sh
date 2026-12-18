#!/bin/bash
# demo.sh -- openzfs/zfs#20239 (@abehring) soak on a KASAN kernel.
#
# The report: Debian 13, 6.12.121, zfs 2.4.5, a heavy `rsync -aHAX` of a
# backup tree with many hardlinks; arc_prune_task -> zfs_prune ->
# prune_icache_sb -> evict -> inode_io_list_del oopses on a clean, unused
# inode that is still on a writeback list with i_wb == NULL.  Reading the
# code finds no ZFS path to that state, so it needs a use-after-free or a
# stray write somewhere.  This image runs the workload on Debian 13's
# 6.12.121 rebuilt with KASAN (generic, inline), DEBUG_LIST, DEBUG_OBJECTS
# and SLUB_DEBUG (target debian13kasan), with the OpenZFS modules KASAN-
# instrumented too, and watches the kernel log.
#
# Workload (as zfs-bug-hunt repros/i20239/repro.sh): a tmpfs source with a
# backup-style tree (NFILES files, every 5th/11th hardlinked, every 7th with
# a user xattr, NSNAP hardlinked "snapshots"), rsync'ed with -aHAX into
# PAR datasets again and again, with a tiny ARC (ARC_MAX) so arc_prune keeps
# calling zfs_prune, echo 2 > drop_caches every DROP seconds, the rsyncs in
# a cgroup with memory.max=MEMCG, and (CHURN=1) zfs snapshot / rollback /
# unmount / mount of the target datasets while the rsyncs run.
#
#   -> "RESULT BUG: ..." on any KASAN or KFENCE report, list corruption,
#      ODEBUG report, oops, BUG, WARNING, ZFS VERIFY/PANIC or hung task in
#      the kernel log (the report is printed above it);
#   -> "RESULT OK: ..." after DURATION seconds with none.
#
# Settings (podman run -e NAME=VALUE): DURATION=900 NFILES=40000 NSNAP=6
# PAR=2 ARC_MAX=134217728 XATTR=sa ATIME=on RELATIME=off DROP=0.5
# MEMCG=256M CHURN=1.   Run as root:  /demo/demo.sh
set -u
eval "$(/demo/bin/zr env 2>/dev/null)"
DURATION=${DURATION:-900}; NFILES=${NFILES:-40000}; NSNAP=${NSNAP:-6}; PAR=${PAR:-2}
ARC_MAX=${ARC_MAX:-134217728}; XATTR=${XATTR:-sa}; ATIME=${ATIME:-on}; RELATIME=${RELATIME:-off}
DROP=${DROP:-0.5}; MEMCG=${MEMCG:-256M}; CHURN=${CHURN:-1}
PATH=/demo/bin:$PATH
SRC=/srv/src W=/var/tmp/i20239
mkdir -p $SRC $W
read -r -a V <<< "${DEMO_DISKS:-}"
[ ${#V[@]} -ge 1 ] || { truncate -s 4G $W/tank.img; V=($W/tank.img); }

PAT='BUG: KASAN|BUG: KFENCE|list_(add|del)[a-z_]* corruption|ODEBUG:|BUG: unable to handle|BUG: kernel|general protection fault|kernel BUG at|Oops|WARNING: CPU|blocked for more than|VERIFY[0-9]*\(|PANIC at|Poison overwritten|Redzone|Object padding|BUG: Bad page|UBSAN:'
found() { dmesg | grep -qE "$PAT"; }
report() {	# print the first report (from a little before it), then RESULT BUG
	local n first
	n=$(dmesg | grep -nE "$PAT" | head -1 | cut -d: -f1)
	first=$(dmesg | sed -n "${n}p" | sed 's/^\[[^]]*\] //')
	echo; echo "== kernel log from the first report"
	dmesg | tail -n +"$(( n > 5 ? n - 5 : 1 ))" | head -150
	echo
	echo "arc_prune calls: $(prunes); rounds: $round; $(( $(date +%s) - T0 )) s"
	zpool export -f tank 2>/dev/null
	echo "RESULT BUG: kernel report during the #20239 workload: $first"
	exit 1
}
prunes() { awk '/^arc_prune / {print $3}' /proc/spl/kstat/zfs/arcstats 2>/dev/null; }
step() { echo; echo "== $*"; }
run() { echo "# $*"; eval "$@"; }

echo "build: ${DEMO_BUILD:-?} $(cat /etc/zfshunt-build 2>/dev/null)"
echo "kernel: $(uname -r)  zfs: $(cat /sys/module/zfs/version 2>/dev/null)"
grep -o 'kasan[^ ]*' /proc/cmdline; dmesg | grep -m1 -i 'KernelAddressSanitizer' || echo "(no KASAN banner in the kernel log)"
echo "settings: DURATION=$DURATION NFILES=$NFILES NSNAP=$NSNAP PAR=$PAR ARC_MAX=$ARC_MAX XATTR=$XATTR ATIME=$ATIME RELATIME=$RELATIME DROP=$DROP MEMCG=$MEMCG CHURN=$CHURN"
round=0 T0=$(date +%s)
echo 120 >/proc/sys/kernel/hung_task_timeout_secs 2>/dev/null
echo 0 >/proc/sys/kernel/hung_task_panic 2>/dev/null
[ -w /sys/module/kfence/parameters/sample_interval ] && echo 10 >/sys/module/kfence/parameters/sample_interval
found && { echo "a report before the workload started:"; report; }

step "source: tmpfs, $NFILES files x $NSNAP hardlinked snapshots"
mount -t tmpfs -o size=2g,mode=755 tmpfs $SRC || { echo "RESULT ERROR: tmpfs"; exit 2; }
/demo/populate $SRC "$NFILES" "$NSNAP" || { echo "RESULT ERROR: populate failed"; exit 2; }
echo "   $(find $SRC | wc -l) names"

step "pool: xattr=$XATTR acltype=posixacl atime=$ATIME relatime=$RELATIME, zfs_arc_max=$ARC_MAX"
zpool destroy -f tank 2>/dev/null
run "zpool create -f -o cachefile=none -O xattr=$XATTR -O acltype=posixacl -O atime=$ATIME -O relatime=$RELATIME tank ${V[0]}" ||
	{ echo "RESULT ERROR: zpool create"; exit 2; }
echo "$ARC_MAX" >/sys/module/zfs/parameters/zfs_arc_max
echo 2 >/sys/module/zfs/parameters/zfs_arc_dnode_limit_percent 2>/dev/null

CG=
if [ -n "$MEMCG" ]; then
	mkdir -p /sys/fs/cgroup
	mountpoint -q /sys/fs/cgroup || mount -t cgroup2 none /sys/fs/cgroup
	echo +memory >/sys/fs/cgroup/cgroup.subtree_control 2>/dev/null
	mkdir -p /sys/fs/cgroup/rsync && echo "$MEMCG" >/sys/fs/cgroup/rsync/memory.max && CG=/sys/fs/cgroup/rsync
	echo "   rsync cgroup: ${CG:-none} memory.max=$(cat $CG/memory.max 2>/dev/null)"
fi

dropper() { echo 4 >/proc/sys/vm/drop_caches; while :; do echo 2 >/proc/sys/vm/drop_caches; sleep "$DROP"; done; }
churner() {	# snapshots, rollbacks and remounts of datasets the rsyncs write to
	local i=0 ds
	while :; do
		i=$((i + 1)); ds=tank/dst$(( i % PAR + 1 ))
		zfs snapshot "$ds@c$i" 2>/dev/null
		case $(( i % 6 )) in
		2) zfs rollback -r "$ds@c$i" 2>/dev/null ;;
		4) zfs umount -f "$ds" 2>/dev/null; zfs mount "$ds" 2>/dev/null ;;
		5) ls /"$ds"/.zfs/snapshot/"c$i" >/dev/null 2>&1 ;;
		esac
		[ $(( i % 20 )) = 0 ] && for s in $(zfs list -H -t snapshot -o name -s creation "$ds" 2>/dev/null | head -n -3); do
			zfs destroy "$s" 2>/dev/null; done
		sleep 2
	done
}
for j in $(seq 1 "$PAR"); do zfs create tank/dst$j; done
[ "$DROP" != 0 ] && { dropper & DP=$!; }
[ "$CHURN" = 1 ] && { churner & CP=$!; }

step "rsync -aHAX rounds for $DURATION s"
while [ $(( $(date +%s) - T0 )) -lt "$DURATION" ]; do
	round=$((round + 1)); pids=()
	for j in $(seq 1 "$PAR"); do
		( [ -n "$CG" ] && echo $BASHPID >"$CG/cgroup.procs"
		  exec rsync -aHAX $SRC/ /tank/dst$j/ ) >/dev/null 2>&1 & pids+=($!)
	done
	while :; do
		alive=0; for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null && alive=1; done
		found && { kill "${pids[@]}" ${DP:-} ${CP:-} 2>/dev/null; report; }
		[ $alive = 1 ] || break
		[ $(( $(date +%s) - T0 )) -lt $(( DURATION + 1800 )) ] || { echo "rsync stuck for 30 min past DURATION"; dmesg | tail -50; echo "RESULT BUG: rsync made no progress (hang)"; exit 1; }
		sleep 2
	done
	echo "   round $round: $(( $(date +%s) - T0 )) s, arc_prune $(prunes)"
	# reruns: remove a slice of each target so the next round recreates
	# files and hardlinks
	for j in $(seq 1 "$PAR"); do find /tank/dst$j -name 'f*7' -delete 2>/dev/null; done
done
kill ${DP:-} ${CP:-} 2>/dev/null; wait 2>/dev/null
found && report
step "end state"
run "zpool status -x tank"
zpool export tank 2>/dev/null || zpool export -f tank
found && report
echo "RESULT OK: no KASAN, list corruption, ODEBUG, oops, WARNING or hang report in $round rounds, $(( $(date +%s) - T0 )) s, $(prunes) arc_prune calls"
