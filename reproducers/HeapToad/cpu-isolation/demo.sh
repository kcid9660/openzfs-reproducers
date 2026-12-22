#!/bin/bash
# demo.sh -- openzfs/zfs#8908 (PR #20335, @HeapToad): SPL and ZFS kernel
# threads ignore CPU isolation.
#
# The demo isolates CPUs 2-3 at run time with a cgroup v2 cpuset isolated
# partition (the PR reads that through cpuset_cpu_is_isolated() on 6.8-6.19
# kernels; isolcpus= and nohz_full= need boot parameters, which this image
# cannot set), then:
#   1. before isolating: the CPUs the existing ZFS threads may use;
#   2. isolate CPUs 2-3; create pool iso1: its new threads' CPUs;
#   3. spl_taskq_thread_bind=1; create pool iso2: the CPUs its bound taskq
#      threads are pinned to;
#   4. thread counts of a CPU-percentage taskq (dp_zil_clean_taskq, 100%)
#      for each pool.
#
#   master (bug): new threads may run on CPUs 0-3, bound threads are pinned
#     to 2 and 3 as well -> "RESULT BUG"
#   PR (fix):     new threads only on 0-1, bound threads only on 0 and 1,
#     iso1's taskq sized for 2 CPUs -> "RESULT OK"
#
# Run as root:  /demo/demo.sh      about 1 minute.
set -u
CG=/sys/fs/cgroup ISO=2-3
step() { echo; echo "### $*"; }
run() { echo "# $*"; "$@"; }
st() { echo "# zpool status -v $1"; zpool status -v $1 2>&1 | sed 's/^/  /'; }
read -r -a V <<< "${DEMO_DISKS:-}"
if [ ${#V[@]} -lt 2 ]; then V=(); for i in 1 2; do truncate -s 1G /var/tmp/iso$i; V+=(/var/tmp/iso$i); done; fi
# kthreads (children of kthreadd) that belong to ZFS/SPL, as "PID COMM CPUS"
zthreads() {
	local d pid comm ppid cpus
	for d in /proc/[0-9]*; do
		pid=${d#/proc/}
		ppid=$(awk '/^PPid:/ { print $2 }' $d/status 2>/dev/null) || continue
		[ "$ppid" = 2 ] || continue
		comm=$(cat $d/comm 2>/dev/null) || continue
		case $comm in
		z_*|txg_*|dp_*|spl_*|arc_*|dbu_*|dbuf_*|zvol*|mmp|l2arc*|zthr*|metaslab*|zil_*|vdev_*|sysevent|zfs_*|spa_*|kcf_*|zstd*|dsl_*|ddt_*|special_*) ;;
		*) continue ;;
		esac
		cpus=$(awk '/^Cpus_allowed_list:/ { print $2 }' $d/status 2>/dev/null)
		echo "$pid $comm $cpus"
	done
}
# summary FILE: "N threads may run on CPUS" lines, and the first few names
summary() { awk '{ n[$3]++; if (length(ex[$3]) < 60) ex[$3] = ex[$3] " " $2 } END { for (c in n) printf "  %4d threads: Cpus_allowed_list %-6s e.g.%s\n", n[c], c, ex[c] }' "$1" | sort -k5; }
onisolated() { awk -v iso="$ISO" '$3 != "0-1" && $3 != "0" && $3 != "1"' "$1"; }

echo "kernel $(uname -r); CPUs online $(cat /sys/devices/system/cpu/online); zfs $(cat /sys/module/zfs/version); build: $DEMO_BUILD"
echo "spl_taskq_thread_bind=$(cat /sys/module/spl/parameters/spl_taskq_thread_bind)"

step "1. no isolation: the CPUs existing ZFS/SPL threads may use"
zthreads > /tmp/t0
summary /tmp/t0

step "2. isolate CPUs $ISO (cgroup v2 cpuset isolated partition), create pool iso1"
grep -q " $CG cgroup2 " /proc/mounts || run mount -t cgroup2 none $CG
echo "+cpuset" > $CG/cgroup.subtree_control
mkdir -p $CG/iso
run sh -c "echo $ISO > $CG/iso/cpuset.cpus"
run sh -c "echo isolated > $CG/iso/cpuset.cpus.partition"
echo "# cat $CG/iso/cpuset.cpus.partition: $(cat $CG/iso/cpuset.cpus.partition)"
echo "# cat $CG/cpuset.cpus.isolated: $(cat $CG/cpuset.cpus.isolated 2>/dev/null)"
[ "$(cat $CG/iso/cpuset.cpus.partition)" = isolated ] ||
    { echo "RESULT ERROR: could not make an isolated partition"; exit 2; }
echo "# existing threads after isolating (the kernel's cpuset update moves unbound kthreads):"
zthreads > /tmp/t1; summary /tmp/t1
run zpool create -f -o cachefile=none iso1 "${V[0]}" || { echo "RESULT ERROR: zpool create iso1"; exit 2; }
dd if=/dev/urandom of=/iso1/f bs=1M count=32 status=none; zpool sync iso1
zthreads > /tmp/t2
awk 'NR == FNR { old[$1] = 1; next } !($1 in old)' /tmp/t0 /tmp/t2 > /tmp/new1
echo "# $(wc -l < /tmp/new1) ZFS threads created since step 1:"
summary /tmp/new1
st iso1

step "3. spl_taskq_thread_bind=1, create pool iso2"
run sh -c "echo 1 > /sys/module/spl/parameters/spl_taskq_thread_bind"
run zpool create -f -o cachefile=none iso2 "${V[1]}" || { echo "RESULT ERROR: zpool create iso2"; exit 2; }
dd if=/dev/urandom of=/iso2/f bs=1M count=32 status=none; zpool sync iso2
zthreads > /tmp/t3
awk 'NR == FNR { old[$1] = 1; next } !($1 in old)' /tmp/t2 /tmp/t3 > /tmp/new2
echo "# $(wc -l < /tmp/new2) ZFS threads created by iso2 (bound taskq threads show one CPU):"
summary /tmp/new2
echo 0 > /sys/module/spl/parameters/spl_taskq_thread_bind
st iso2

step "4. CPU-percentage taskq sizing (dp_zil_clean_taskq, 100% of CPUs)"
n1=$(awk '$2 == "dp_zil_clean_ta" || $2 == "dp_zil_clean_taskq"' /tmp/new1 | wc -l)
n2=$(awk '$2 == "dp_zil_clean_ta" || $2 == "dp_zil_clean_taskq"' /tmp/new2 | wc -l)
echo "  iso1: $n1 dp_zil_clean_taskq threads; iso2: $n2"

step "5. verdict"
b1=$(onisolated /tmp/new1 | wc -l); b2=$(onisolated /tmp/new2 | wc -l)
echo "  new threads that may run on isolated CPUs $ISO: iso1 $b1 of $(wc -l < /tmp/new1), iso2 $b2 of $(wc -l < /tmp/new2)"
onisolated /tmp/new1 /tmp/new2 | head -8 | sed 's/^/    /'
k=$(dmesg | grep -aE 'VERIFY|PANIC|BUG:|Oops|WARNING:' | head -5)
[ -z "$k" ] || { echo "$k" | sed 's/^/  /'; echo "RESULT BUG: kernel report"; exit 1; }
if [ "$b1" -gt 0 ] || [ "$b2" -gt 0 ]; then
	echo "RESULT BUG: $((b1 + b2)) new ZFS threads may run on the isolated CPUs $ISO"
	exit 1
fi
echo "RESULT OK: every new ZFS thread is kept to CPUs 0-1 (unbound and bound)"
