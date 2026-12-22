#!/bin/bash
# demo.sh -- openzfs/zfs#20346 (@amotin, "Limit sync reservations by
# pool-wide dirty data"): does a plain async `zfs destroy` still free its
# space while writers keep the pool at the write throttle's dirty limit?
#
# #20346 adds a pool-wide check to dsl_scan_async_block_should_pause():
# pause async frees when the pool's dirty data (all txgs) is above 90% of
# zfs_dirty_data_max.  That function runs before every async free,
# including plain (non-dedup, non-clone) frees, which reserve nothing.
#
# Setup: one run disk, slowed with `zinject -D 40:1` (40 ms per I/O, one
# lane), zfs_dirty_data_max = 32 MiB, zfs_vdev_aggregation_limit = 128K,
# zfs_delay_scale = 100000 (the throttle's balance point then sits above
# the 90% the PR checks; with the default 500000 it sits near 89% on this
# disk's drain rate).  A 512 MiB file in 4K records (no compression, no
# dedup, no clones) is written and synced first.  Then 8 writers do 4K
# random buffered writes for 150 s; at t=20 s the file's dataset is
# destroyed (async destroy) and `zpool get freeing` is sampled every 5 s,
# with how much the last synced txg dirtied (the pool is at its dirty
# limit when that is near 32 MiB) and the dmu_tx throttle counters.
#
# RESULT OK:  the destroy finished (freeing 0) while the writers ran.
# RESULT BUG: freeing still held at least half of the dataset when the
#             writers stopped; it drains only after they stop.
set -u
. /etc/demo-env 2>/dev/null
P=r20346
D=${DEMO_DISK:?}
M=/sys/module/zfs/parameters
WRITE_S=150 DESTROY_AT=20 DDM_MIB=32
x() { echo "# $*"; "$@"; }
mib() { echo $(( $1 / 1048576 )); }
freeing() { zpool get -Hp -o value freeing $P; }
lastc() { awk '$3=="C"{d=$4} END{print int(d/1048576)}' /proc/spl/kstat/zfs/$P/txgs; }
txs() { awk '$1=="dmu_tx_dirty_delay"||$1=="dmu_tx_dirty_over_max"{printf "%s=%s ", substr($1,8), $3}' /proc/spl/kstat/zfs/dmu_tx; }
echo "=== openzfs/zfs#20346: async destroy under writers at the dirty limit ($DEMO_BUILD build)"
echo "build: $(head -1 /etc/zfshunt-build 2>/dev/null)"
[ -f /demo/builds.txt ] && sed -n "s/^$DEMO_BUILD: /this image: /p" /demo/builds.txt
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none -O compression=off $P $D || { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs create -o recordsize=4K $P/victim
echo "# dd if=/dev/urandom of=/$P/victim/f bs=1M count=512"
dd if=/dev/urandom of=/$P/victim/f bs=1M count=512 status=none
x zpool sync $P
x zfs create -o recordsize=4K $P/w
x zfs list -o name,used,referenced,recordsize,compression,dedup -r $P
x zpool status -v $P
echo $((DDM_MIB*1024*1024)) > $M/zfs_dirty_data_max
echo 100000 > $M/zfs_delay_scale
echo 131072 > $M/zfs_vdev_aggregation_limit
echo "# zfs_dirty_data_max=$(cat $M/zfs_dirty_data_max) ($DDM_MIB MiB) zfs_vdev_aggregation_limit=$(cat $M/zfs_vdev_aggregation_limit) zfs_delay_scale=$(cat $M/zfs_delay_scale) zfs_delay_min_dirty_percent=$(cat $M/zfs_delay_min_dirty_percent) (the PR pauses async frees above $((DDM_MIB*90/100)) MiB pool-wide)"
x zinject -d $D -D 40:1 $P >/dev/null || { echo "RESULT ERROR: zinject -D failed"; exit 2; }
echo 1 > $M/zfs_dbgmsg_enable; echo 0 > /proc/spl/kstat/zfs/dbgmsg
echo "# /demo/rwriter /$P/w 8 64 $WRITE_S &    (8 jobs, 4K random buffered writes, ${WRITE_S} s)"
/demo/rwriter /$P/w 8 64 $WRITE_S > /tmp/writers.txt 2>&1 &
wpid=$!
t0=$(date +%s)
el() { echo $(( $(date +%s) - t0 )); }
while [ "$(el)" -lt $DESTROY_AT ]; do sleep 1; done
echo "  t=$(el)s last synced txg dirtied $(lastc) MiB (limit $DDM_MIB)  $(txs)"
x zfs destroy $P/victim
f0=$(freeing) td=$(el)
echo "  t=${td}s freeing=$(mib $f0) MiB (zfs destroy returned)"
maxd=0 done_at= last=$f0
while kill -0 $wpid 2>/dev/null && [ "$(el)" -lt $((WRITE_S - 3)) ]; do
	sleep 5
	f=$(freeing) d=$(lastc)
	[ "$d" -gt "$maxd" ] && maxd=$d
	echo "  t=$(el)s freeing=$(mib $f) MiB   last synced txg dirtied $d MiB  $(txs)"
	[ "$f" = 0 ] && [ -z "$done_at" ] && done_at=$(el)
	last=$f
done
echo "# async-destroy progress while the writers ran (dbgmsg 'freed N blocks'):"
grep -E 'freed [0-9]+ blocks' /proc/spl/kstat/zfs/dbgmsg | sed 's/^/    /' | tail -12
wait $wpid
echo "== writers stopped at t=$(el)s: $(cat /tmp/writers.txt)"
drained=
for i in $(seq 1 18); do
	f=$(freeing)
	echo "  +$((i*5-5))s after the writers: freeing=$(mib $f) MiB"
	[ "$f" = 0 ] && { drained=1; break; }
	sleep 5
done
x zinject -c all >/dev/null
x zpool status -v $P
x zfs list -r $P
x zpool export $P
half=$(( 256 * 1048576 ))
if [ "$maxd" -lt $((DDM_MIB * 3 / 4)) ]; then
	echo "RESULT ERROR: the writers did not hold the pool at the dirty limit (largest synced txg $maxd MiB of $DDM_MIB)"; exit 2
elif [ -z "$drained" ]; then
	echo "RESULT ERROR: freeing did not drain within 90 s after the writers stopped"; exit 2
elif [ -n "$done_at" ]; then
	echo "RESULT OK: the async destroy freed 512 MiB by t=${done_at}s while the writers held the pool at the dirty limit (synced txgs up to $maxd MiB of $DDM_MIB)"
elif [ "$last" -ge "$half" ]; then
	echo "RESULT BUG: async destroy stalled under writers at the dirty limit: freeing $(mib $f0) MiB at the destroy, still $(mib $last) MiB when the writers stopped ~$((WRITE_S - td)) s later; freed only after they stopped"
else
	echo "RESULT ERROR: partial progress: freeing $(mib $last) MiB when the writers stopped (neither stalled nor finished)"; exit 2
fi
