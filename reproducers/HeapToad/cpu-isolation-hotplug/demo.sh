#!/bin/bash
# demo.sh -- CPU hotplug after a cpuset isolated partition, on a debug build.
#
# spl_taskq_prepare_down() (CPU going down) recomputes tq_maxthreads of
# every TASKQ_THREADS_CPU_PCT taskq and, for a non-dynamic one, expects it
# to have dropped by exactly one: ASSERT3U(tq_maxthreads, ==, tq_nthreads - 1).
# On master the count is num_online_cpus(), which only hotplug changes.
# PR #20335 counts online housekeeping CPUs instead, and a cpuset isolated
# partition made after the taskq was created changes that count too.
#   1. pool hp with 4 CPUs online: dp_zil_clean_taskq (100%, prepopulated,
#      not dynamic) gets 4 threads;
#   2. isolate CPUs 2-3 (cgroup v2 isolated partition);
#   3. offline CPU 3, then online it again; thread counts after each.
#
#   PR head: VERIFY3U(2 == 3) PANIC in spl_taskq_prepare_down() -> "RESULT BUG"
#   master:  no kernel report -> "RESULT OK"
set -u
CG=/sys/fs/cgroup
step() { echo; echo "### $*"; }
run() { echo "# $*"; "$@"; }
nthr() { cat /proc/[0-9]*/comm 2>/dev/null | grep -c '^dp_zil_clean_ta'; }
read -r -a V <<< "${DEMO_DISKS:-}"
[ ${#V[@]} -ge 1 ] || { truncate -s 1G /var/tmp/hp; V=(/var/tmp/hp); }
echo "kernel $(uname -r); CPUs online $(cat /sys/devices/system/cpu/online); zfs $(cat /sys/module/zfs/version); build: $DEMO_BUILD"
K=$(dmesg | wc -l)

step "1. pool hp; dp_zil_clean_taskq threads"
run zpool create -f -o cachefile=none hp "${V[0]}" || { echo "RESULT ERROR: zpool create"; exit 2; }
echo "  dp_zil_clean_taskq threads: $(nthr)"

step "2. isolate CPUs 2-3 (cgroup v2 cpuset isolated partition)"
grep -q " $CG cgroup2 " /proc/mounts || run mount -t cgroup2 none $CG
echo "+cpuset" > $CG/cgroup.subtree_control
mkdir -p $CG/iso
echo 2-3 > $CG/iso/cpuset.cpus
echo isolated > $CG/iso/cpuset.cpus.partition
echo "  partition: $(cat $CG/iso/cpuset.cpus.partition); isolated CPUs: $(cat $CG/cpuset.cpus.isolated 2>/dev/null)"

step "3. offline CPU 3 (in the background: a panic parks the writer)"
( echo 0 > /sys/devices/system/cpu/cpu3/online ) & w=$!
for ((i = 0; i < 100; i++)); do kill -0 $w 2>/dev/null || break; sleep 0.1; done
if kill -0 $w 2>/dev/null; then echo "  offline did not return in 10 s"; else wait $w; echo "  offline rc=$?"; fi
echo "  CPUs online: $(cat /sys/devices/system/cpu/online); dp_zil_clean_taskq threads: $(nthr)"
k=$(dmesg | sed -n "$((K + 1)),\$p" | grep -aE 'VERIFY|PANIC|BUG:|Oops|spl_taskq_prepare_down|Call Trace' | head -8)
if [ -n "$k" ]; then
	echo "$k" | sed 's/^/  /'
	echo "RESULT BUG: kernel report when a CPU went down after the isolated partition was made"
	exit 1
fi
run sh -c "echo 1 > /sys/devices/system/cpu/cpu3/online"
echo "  CPUs online: $(cat /sys/devices/system/cpu/online); dp_zil_clean_taskq threads: $(nthr)"
k=$(dmesg | sed -n "$((K + 1)),\$p" | grep -aE 'VERIFY|PANIC|BUG:|Oops|Call Trace' | head -8)
[ -z "$k" ] || { echo "$k" | sed 's/^/  /'; echo "RESULT BUG: kernel report after onlining"; exit 1; }
echo "# zpool status -v hp"; zpool status -v hp | sed 's/^/  /'
echo "RESULT OK: CPU 3 went down and up with the isolated partition in place; no kernel report"
