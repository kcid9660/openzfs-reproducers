#!/bin/bash
# demo.sh -- bug #443: a read error on a dataset's accounting ZAP (the
# user/group/project-used objects) panics txg sync.
#
# do_userquota_cacheflush() applies each txg's per-ID space deltas with
#   VERIFY0(zap_increment(os, DMU_{USER,GROUP,PROJECT}USED_OBJECT, ...))
# in syncing context (dp_sync_taskq).  zap_increment() has to read the ZAP's
# block; if that read fails (EIO, ECKSUM, ENXIO from a failing disk), the
# VERIFY0 panics (it is compiled into release builds too) and txg_sync waits
# behind it forever.  The demo uses the project-used object (-3,
# 0xfffffffffffffffd); the user (-1) and group (-2) objects take the same path.
#
# 200 files with their own uid, gid and project id make each accounting ZAP a
# real on-disk block (with a few IDs it compresses to an embedded block
# pointer, whose "read" can't fail).  The demo runs over four boots; the host
# cuts the power between them, as a watchdog or an admin would reset a
# panicked host (the fixed build gets the same reboots):
#   boot 1 (A, the live path): export + import (the ZAPs aren't cached),
#      zinject a read error (EIO) on block 0 of object -3, write a file into
#      project 7, zpool sync
#      repro: VERIFY0(zap_increment(os, DMU_PROJECTUSED_OBJECT, ...)) failed (5),
#             PANIC at dmu_objset.c, zpool sync never returns
#      fixed: no panic; the error log names <0xfffffffffffffffd>, an ereport
#             has zio_object 0xfffffffffffffffd; more writes work; after
#             zinject -c all the next write's sync applies the deferred delta,
#             and project 7's accounting is right (after an export/import too)
#   boot 2 (B): a new pool; both ditto copies of object -3's block are
#      overwritten on the disk (zdb gives the DVAs); import + write + sync
#   boot 3 (B again): import + write + sync, as every boot of a root pool
#      would do
#      repro: the same panic on both boots (a boot loop); a scrub can't
#             repair the block (both copies are bad)
#      fixed: both boots survive; the permanent error stays logged
#   boot 4: a read-only import: the data reads, `zfs projectspace` fails with
#      an I/O error (the block is still unreadable), on both builds
#   repro -> "RESULT BUG: ..."   fixed -> "RESULT OK: ..."
# Pool demo443 on the run disk $DEMO_DISK.  Exported at the end.
# About 3 minutes (four boots).
set -u
P=demo443 FS=demo443/fs M=/demo443/fs D=/var/tmp/demo443 R=/root/.demo443
OBJ=fffffffffffffffd	# DMU_PROJECTUSED_OBJECT (-3)
mkdir -p $D /etc/zfs
V=${DEMO_DISK:-}

run() { echo "\$ $*"; "$@"; }
# bg_out FILE SECS CMD...: run CMD with its output in FILE; false if it
# hasn't finished after SECS (it is left running: a wedged pool can't be killed)
bg_out() {
	local f=$1 s=$2 pid i; shift 2
	"$@" >"$f" 2>&1 </dev/null &
	pid=$!
	for i in $(seq $((s * 5))); do kill -0 $pid 2>/dev/null || break; sleep 0.2; done
	kill -0 $pid 2>/dev/null && return 1
	wait $pid; return 0
}
st() {	# [label]: the pool's state after a step
	echo "--- zpool status -v $P${1:+   ($1)}"
	bg_out $D/st.out 15 zpool status -v $P || echo "    (zpool status -v is still blocked after 15 s)"
	sed 's/^/    /' $D/st.out
}
result() {	# the RESULT line, also through the kernel's console
	echo N >/sys/module/printk/parameters/time 2>/dev/null
	echo "<2>$1" >/dev/kmsg 2>/dev/null
	echo; echo "$1"
}
die() { result "RESULT ERROR: $*"; exit 2; }
# note TEXT: a line in $R on the root disk, which survives the power cut.
# Only this file is synced: a global sync would wait on a wedged pool.
note() { echo "$*" >>$R; sync $R 2>/dev/null; }
got() { grep "^$1 " $R 2>/dev/null | tail -1 | cut -d' ' -f2-; }
kpanic() { dmesg | grep -qE 'PANIC at'; }
# powercut: ask the host to cut the power (it never answers: the VM is gone).
# The request is sent again if the VM is still running 30 s later: right
# after a power cut a request on the host channel has been seen to get lost.
powercut() {
	local i
	for i in 1 2 3 4 5; do
		timeout 30 zr trigger powercut
		echo "  (still running after 30 s: asking the host again)"
	done
	die "still running after the power cut"
}
# p7: project 7's "used objused" from zfs projectspace -p
p7() { zfs projectspace -Hp -o name,used,objused $FS 2>/dev/null | awk '$1 == 7 { print $2, $3 }'; }
import() {	# [OPTIONS]: import the pool from the run disk
	run zpool import -f -o cachefile=none -d "${V%/*}" "$@" $P || die "zpool import $P failed"
}
# sync_watch: zpool sync in the background, watching the kernel log for 90 s.
# 0: it returned; 1: a PANIC (PANICLINE is the VERIFY line); 2: hung, no panic
sync_watch() {
	local sp i
	echo "\$ zpool sync $P"
	zpool sync $P >$D/sync.out 2>&1 </dev/null &
	sp=$!
	for i in $(seq 90); do kpanic && break; kill -0 $sp 2>/dev/null || break; sleep 1; done
	sleep 1
	if kpanic; then
		echo "  the kernel log:"
		dmesg | grep -E -A12 'VERIFY|PANIC at' | head -16 | sed 's/^/    /'
		PANICLINE=$(dmesg | grep -m1 -oE 'VERIFY.*failed \([0-9]+\)')
		if kill -0 $sp 2>/dev/null; then
			echo "  zpool sync (pid $sp): still waiting: txg_sync is stuck behind the panicked dp_sync_taskq"
		else
			echo "  zpool sync (pid $sp): returned"
		fi
		return 1
	fi
	if kill -0 $sp 2>/dev/null; then
		echo "  zpool sync: still waiting after 90 s, no panic"
		return 2
	fi
	wait $sp; local rc=$?
	echo "  zpool sync returned $rc"
	return 0
}
# mkpool: a new pool on the run disk; a directory in project 7 with three
# files; 200 files with their own uid, gid and project id
mkpool() {
	local i f
	zinject -c all >/dev/null 2>&1
	zpool destroy -f $P 2>/dev/null
	zpool labelclear -f "$V" 2>/dev/null
	run zpool create -f -o cachefile=none -O mountpoint=/$P $P "$V" || die "zpool create failed"
	run zfs create $FS || die "zfs create failed"
	run mkdir $M/d
	run zfs project -s -p 7 $M/d || die "zfs project failed"
	for i in 1 2 3; do run dd if=/dev/urandom of=$M/d/f$i bs=64k count=4 status=none; done
	echo "\$ (200 files ids/u1..u200: file i is owned by uid 10000+i, gid 20000+i, in project 100+i)"
	mkdir $M/ids
	for i in $(seq 1 200); do
		f=$M/ids/u$i; echo $i >$f
		chown $((10000 + i)):$((20000 + i)) $f && zfs project -p $((100 + i)) $f ||
		    die "can't set the ids of $f"
	done
	run zpool sync $P
	run zpool sync $P
	echo "  accounting entries: zfs userspace $(zfs userspace -H $FS | wc -l)," \
	    "groupspace $(zfs groupspace -H $FS | wc -l), projectspace $(zfs projectspace -H $FS | wc -l)"
	echo "\$ zfs projectspace -p $FS -s name"; zfs projectspace -p $FS -s name 2>&1 | awk 'NR == 1 || $2 == 7' | sed 's/^/    /'
}
# zapbp: with the pool exported, zdb's view of object -3's block (sets DVAS)
zapbp() {
	echo "\$ zdb -e -p ${V%/*} -dddddd $FS -- -3    (the project-used ZAP, object 0x$OBJ)"
	zdb -e -p "${V%/*}" -dddddd $FS -- -3 >$D/zdb.txt 2>&1
	grep -E 'microzap|Fat ZAP|^ +Object|^ +-?[0-9]+ +[0-9]|^ +[0-9]+ +L0 ' $D/zdb.txt | head -8 | sed 's/^/    /'
	DVAS=$(awk '/ L0 / && !/EMBEDDED/ { for (i = 3; i <= NF; i++) if ($i ~ /^[0-9]+:[0-9a-f]+:[0-9a-f]+$/) print $i }' $D/zdb.txt)
	grep -q ' L0 .*EMBEDDED' $D/zdb.txt && echo "  block 0 is EMBEDDED (in its block pointer): its read can't fail"
	echo "  block 0's DVAs (copies on the disk): ${DVAS:-none}" | tr '\n' ' '; echo
}
# boot_write N: import, write a file into project 7, sync (boot N of the
# damaged pool); on a panic, power cut
boot_write() {
	local n=$1 key=B$1 h
	import
	st "imported (boot $((n + 1)) of 4)"
	echo; echo "## B$n.2 write a file into project 7 and sync: the txg applies project 7's delta, which reads the damaged block"
	run dd if=/dev/urandom of=$M/d/boot$n bs=64k count=2 status=none
	h=$(sha256sum $M/d/boot$n | cut -c1-16)
	sync_watch; case $? in
	1)	st "after the panic"
		note "$key PANIC $PANICLINE"
		echo; echo "## the host cuts the power (a panicked host gets reset)"
		powercut ;;
	2)	st "hung"; note "$key HUNG"; die "zpool sync hung without a panic (B$n)" ;;
	esac
	st "after the sync: the pool is ONLINE, the damaged block is a permanent error"
	run cat $M/d/boot$n >/dev/null && echo "  $M/d/boot$n reads back, sha256 $(sha256sum $M/d/boot$n | cut -c1-16) (written $h)"
	echo "\$ zfs projectspace -p $FS    (the block is still unreadable)"
	zfs projectspace -p $FS 2>&1 | head -3 | sed 's/^/    /'
	grep -E 'accounting' /proc/spl/kstat/zfs/dbgmsg 2>/dev/null | tail -2 | sed 's/^/  dbgmsg: /'
	if zpool status -v $P | grep -q "$FS:<0x$OBJ>"; then
		note "$key OK survived, error logged"
	else
		note "$key FAIL no permanent error for <0x$OBJ>"
	fi
	run zpool export $P || die "export failed"
	echo; echo "## the host cuts the power (a reboot; the pool is exported)"
	powercut
}

echo "# $(uname -sr); build ${DEMO_BUILD:-?}: $(cat /sys/module/zfs/version)"
echo "# vdev: $V"
[ -n "$V" ] || die "needs a run disk (DEMO_DISK)"
phase=$(zr phase 2>/dev/null)

case $phase in
0|'')
	rm -f $R
	echo; echo "################ boot 1 of 4: A, a read error on the accounting ZAP while a write syncs ################"
	echo; echo "## A1 a pool; 200 ids, so each accounting ZAP is a real block on the disk"
	mkpool
	read -r pu0 po0 <<<"$(p7)"
	st "created"
	echo; echo "## A2 export (nothing is cached), the ZAP's block pointer"
	run zpool export $P || die "export failed"
	zapbp
	[ -n "$DVAS" ] || die "object -3 has no block on the disk"
	note "A0 $pu0 $po0"
	zr phase 1
	echo; echo "## A3 import"
	import
	st "imported"
	os=$(zfs get -Hpo value objsetid $FS)
	echo; echo "## A4 zinject: EIO on every read of block 0 of object -3 (0x$OBJ, the project-used ZAP) of $FS (objset $os)"
	run zinject -b "$(printf %x "$os"):$OBJ:0:0" -e io $P || die "zinject failed"
	run zinject
	st "the fault is armed"
	echo; echo "## A5 write a file into project 7 and sync: the txg applies project 7's delta, which reads the ZAP"
	run dd if=/dev/urandom of=$M/d/new1 bs=64k count=2 status=none
	sync_watch; case $? in
	1)	st "after the panic"
		bg_out $D/zi.out 10 zinject && sed 's/^/    /' $D/zi.out
		note "A PANIC $PANICLINE"
		echo; echo "## the host cuts the power (a panicked host gets reset)"
		powercut ;;
	2)	st "hung"; note "A HUNG"; die "zpool sync hung without a panic (A)" ;;
	esac
	fail=
	st "after the sync: the read error is logged against <0x$OBJ>"
	zpool status -v $P | grep -q "$FS:<0x$OBJ>" || fail+="no permanent error for <0x$OBJ>; "
	echo "--- zpool events -v $P: ereports for object 0x$OBJ"
	zpool events -v $P | awk '/^[A-Z][a-z][a-z] / { c = $NF } /zio_object = 0x'$OBJ'/ { n[c]++ }
	    END { for (k in n) printf "    %s: %d with zio_object = 0x'$OBJ'\n", k, n[k] }'
	zpool events -v $P | grep -q "zio_object = 0x$OBJ" || fail+="no ereport for 0x$OBJ; "
	grep -E 'accounting' /proc/spl/kstat/zfs/dbgmsg 2>/dev/null | tail -2 | sed 's/^/  dbgmsg: /'
	run zinject
	echo; echo "## A6 writes keep working (the fault is still armed): another file, sync"
	run dd if=/dev/urandom of=$M/d/new2 bs=64k count=2 status=none
	sync_watch || { note "A FAIL second sync"; die "the second write's sync failed"; }
	echo "\$ zfs projectspace -p $FS    (the ZAP is unreadable while the fault is armed)"
	zfs projectspace -p $FS 2>&1 | awk 'NR == 1 || $2 == 7 || /rror/' | sed 's/^/    /'
	st "after the second write"
	echo; echo "## A7 the read works again (zinject -c all); a third file and sync: the deferred deltas are applied with it"
	run zinject -c all
	run dd if=/dev/urandom of=$M/d/new3 bs=64k count=2 status=none
	sync_watch || { note "A FAIL third sync"; die "the third write's sync failed"; }
	echo "\$ zfs projectspace -p $FS -s name"; zfs projectspace -p $FS -s name 2>&1 | awk 'NR == 1 || $2 == 7' | sed 's/^/    /'
	read -r pu1 po1 <<<"$(p7)"
	echo "  project 7: objused $po0 -> ${po1:-?} (3 new files: expect $((po0 + 3))), used $pu0 -> ${pu1:-?} (expect at least +393216: 3 x 128 KiB)"
	[ "${po1:-x}" = $((po0 + 3)) ] || fail+="project 7 objused ${po1:-?}, not $((po0 + 3)); "
	[ -n "${pu1:-}" ] && [ $((pu1 - pu0)) -ge 393216 ] || fail+="project 7 used grew by $((${pu1:-0} - pu0)) only; "
	st "after zinject -c all and the third write"
	echo; echo "## A8 export + import (read back from the disk)"
	run zpool export $P || die "export failed"
	import
	read -r pu2 po2 <<<"$(p7)"
	echo "  project 7 after the import: used ${pu2:-?} objused ${po2:-?}"
	[ "${pu2:-x} ${po2:-x}" = "$pu1 $po1" ] || fail+="project 7 changed across export/import; "
	st "re-imported"
	run zpool export $P || die "export failed"
	if [ -n "$fail" ]; then note "A FAIL ${fail%; }"
	else note "A OK no panic, error logged, writes kept working, project 7 objused $po0 -> $po1 after zinject -c"; fi
	echo; echo "## the host cuts the power (the reboot the break needs too; the pool is exported)"
	powercut ;;
1)
	echo; echo "################ boot 2 of 4: B, the ZAP's block damaged on the disk ################"
	echo "  boot 1 (A): $(got A)"
	echo; echo "## B1 a new pool with the same 200 ids"
	mkpool
	st "created"
	echo; echo "## B1.1 export; overwrite both copies of object -3's block on the disk"
	run zpool export $P || die "export failed"
	zapbp
	[ -n "$DVAS" ] || die "object -3 has no block on the disk"
	n=0
	for d in $DVAS; do
		off=$((0x$(echo $d | cut -d: -f2))) sz=$((0x$(echo $d | cut -d: -f3)))
		# a DVA's offset is from the end of the two front labels and the boot area (4 MiB)
		run dd if=/dev/urandom of="$V" bs=512 seek=$(((off + 0x400000) / 512)) count=$((sz / 512)) conv=notrunc,fsync status=none
		n=$((n + 1))
	done
	echo "  overwrote $n of $(echo $DVAS | wc -w) copies with random bytes"
	note "B0 $n copies"
	zr phase 2
	echo; echo "## B1.2 import + write + sync, as a boot that mounts and writes the dataset does"
	boot_write 1 ;;
2)
	echo; echo "################ boot 3 of 4: B again: the same import + write + sync after the reboot ################"
	echo "  boot 1 (A): $(got A)"
	echo "  boot 2 (B1): $(got B1)"
	zr phase 3
	boot_write 2 ;;
3)
	echo; echo "################ boot 4 of 4: a read-only import ################"
	echo "  boot 1 (A): $(got A)"
	echo "  boot 2 (B1): $(got B1)"
	echo "  boot 3 (B2): $(got B2)"
	zr phase 0
	echo; echo "## C1 import read-only: nothing is written, so no accounting delta"
	import -o readonly=on
	st "imported read-only"
	run ls $M/d
	run cat $M/ids/u7
	echo "\$ zfs userspace -H $FS | wc -l"; zfs userspace -H $FS 2>&1 | wc -l | sed 's/^/    /'
	echo "\$ zfs projectspace -p $FS    (object -3's block is unreadable)"
	zfs projectspace -p $FS 2>&1 | head -3 | sed 's/^/    /'
	st "the end state"
	run zpool export $P
	a=$(got A) b1=$(got B1) b2=$(got B2)
	npanic=0 which=
	for k in A B1 B2; do
		case $(got $k) in PANIC*) npanic=$((npanic + 1)) which+="$k " ;; esac
	done
	echo; echo "# summary"
	echo "  A  (zinject EIO on the ZAP, write, sync):        $a"
	echo "  B1 (both copies damaged; boot 2: import, write): $b1"
	echo "  B2 (boot 3: import, write again):                $b2"
	rm -f $R
	if [ $npanic = 3 ]; then
		result "RESULT BUG: ${a#PANIC } in do_userquota_cacheflush: a read error on the project-used ZAP panicked txg sync (A), and with its block damaged on the disk every import + write panicked again (2 of 2 boots: a boot loop); only a read-only import works"
		exit 1
	fi
	if [ $npanic -gt 0 ]; then
		result "RESULT BUG: txg sync panicked in $npanic of 3 steps (${which% }): ${a#PANIC }"
		exit 1
	fi
	case "$a|$b1|$b2" in
	OK*'|'OK*'|'OK*)
		result "RESULT OK: no panic: the ZAP read error was logged (<0x$OBJ>), writes kept working and the deferred delta was applied after zinject -c (project 7 right, also after export/import); with the block damaged on the disk, import + write + sync survived 2 of 2 boots"
		exit 0 ;;
	esac
	die "no panic, but: A: $a; B1: $b1; B2: $b2" ;;
*)	zr phase 0; die "unknown phase $phase" ;;
esac
