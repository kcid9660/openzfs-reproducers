#!/bin/bash
# demo.sh -- a block cloned and then freed in the same txg, while an older
# write of that block is still syncing, can't be read or written afterwards
# (openzfs/zfs#20236, also #20013).
#
# Block cloning leaves the block's dbuf DB_NOFILL with a clone record.  When
# the block is freed in the same txg (truncate), dbuf_free_range() drops the
# clone record but leaves the dbuf NOFILL; if an older txg's buffered write
# of the block is still syncing, that older record is now the dbuf's head.
# dmu_buf_get_bp_from_dbuf() then fails with EIO, so the next partial write
# of the block (and a read) fails.  After a truncate to 0 the write path
# skips its pre-read and copies the data into the dbuf, which has no buffer
# (zfs-2.4.5: hardened usercopy "kernel BUG" on a NULL address; master: EIO).
#
# Each case, on block 1 (offset 128K) of a fresh file, recordsize 128K:
#   txg N-1  write 8K into block 1                  (dirty record with data)
#            zinject a 1 s I/O delay, `zpool sync` in the background, and
#            wait until txg N-1 is syncing
#   txg N    clone a donor block into block 1        (FICLONERANGE)
#   txg N    truncate the file to SIZE               (frees block 1)
#   txg N    write 8K of 0xcc at offset 128K
# then the file must hold SIZE bytes of 0xaa, zeros up to 128K, and the 8K
# of 0xcc, before and after an export/import.
#   case A: SIZE=128K    case B: SIZE=0
#
# Builds:
#   bug  openzfs/zfs master (#20236's merge base)  -> "RESULT BUG: ..."
#   fix  eisbaw/zfs pr-bug1 (the head of #20236)   -> "RESULT OK: ..."
# Run as root:  /demo/demo.sh     about a minute.
set -u
P=nofill D=/var/tmp/nofill V=/var/tmp/nofill/vdev0 M=/nofill
BS=131072 WS=8192
TXGS=/proc/spl/kstat/zfs/$P/txgs

run() { echo "# $*"; "$@"; }
st() { echo; echo "## zpool status -v $P"; timeout 20 zpool status -v $P | sed 's/^/   /'; echo; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
fill() { head -c "$2" /dev/zero | tr '\0' "\\$1"; }	# OCTAL COUNT
txg_in() { awk -v s="$1" '$3 == s { t = $1 } END { print t }' $TXGS; }
txg_st() { awk -v t="$1" '$1 == t { print $3 }' $TXGS; }
kbug() { dmesg | grep -aE 'usercopy: Kernel memory|kernel BUG at|BUG: unable to handle|Oops:' | head -5; }
# what the file reads back as: runs of bytes (offset: byte x count), or the read error
show() {
	local out
	if out=$(od -An -v -tx1 -w1 "$1" 2>&1 >/dev/null); [ -n "$out" ]; then
		echo "   read error: $out"; return 1
	fi
	echo "   $(stat -c %s "$1") bytes:"
	od -An -v -tx1 -w1 "$1" | awk '{ if ($1 != b) { if (NR > 1) printf "     %7d: 0x%s x %d\n", s, b, NR - 1 - s; b = $1; s = NR - 1 } } END { if (NR) printf "     %7d: 0x%s x %d\n", s, b, NR - s }'
}

[ -n "${DEMO_BUILD:-}" ] && echo "build: $DEMO_BUILD"
echo "kernel $(uname -r), zfs $(cat /sys/module/zfs/version 2>/dev/null)"
zpool destroy -f $P 2>/dev/null
mkdir -p $D && rm -f $V && truncate -s 1G $V
dmesg -c >/dev/null 2>&1

step "0. pool on a file vdev, recordsize=128K; a 512K donor file to clone from"
run zpool create -f -o cachefile=none -O mountpoint=$M -O recordsize=128K -O compression=off $P $V ||
    die "zpool create failed"
[ -r $TXGS ] || die "no $TXGS"
run dd if=/dev/urandom of=$M/donor bs=$BS count=4 status=none
run zpool sync $P
st
fill 252 $((2 * BS)) >$D/pat-aa; fill 273 $WS >$D/pat-bb; fill 314 $WS >$D/pat-cc
{ fill 252 $BS; fill 314 $WS; } >$D/expect-A
{ fill 000 $BS; fill 314 $WS; } >$D/expect-B

declare -A WHY
# one case: NAME SIZE; sets WHY[NAME] when it fails, returns 0 ok, 1 bug, 2 setup missed, 3 kernel BUG
one() {
	local n=$1 size=$2 f=$M/file-$1 a sp rc=0 err=$D/err
	step "case $n: 1. write 256K of 0xaa to $f and sync (blocks 0 and 1 on disk)"
	run dd if=$D/pat-aa of=$f bs=$BS count=2 status=none
	run zpool sync $P
	step "case $n: 2. txg N-1: write 8K of 0xbb into block 1, then sync it slowly"
	run dd if=$D/pat-bb of=$f bs=$WS seek=16 count=1 conv=notrunc status=none
	a=$(txg_in O)
	echo "-> the write is in open txg $a (N-1)"
	run zinject -d $V -D 1000:4 $P >/dev/null || return 2
	echo "# zpool sync $P &"; zpool sync $P & sp=$!
	local i; for i in $(seq 300); do case $(txg_st "$a") in S) break ;; C) break ;; esac; sleep 0.1; done
	if [ "$(txg_st "$a")" != S ]; then
		zinject -c all >/dev/null; wait $sp
		echo "-> txg $a did not stay syncing; retrying this case"; return 2
	fi
	echo "-> txg $a is syncing (each I/O delayed 1 s)"
	st
	step "case $n: 3. txg N: clone donor block 0 into block 1 of the file (FICLONERANGE)"
	run clonefile -r $M/donor $f 0 $BS $BS || { WHY[$n]="clone failed"; rc=1; }
	if [ $rc = 0 ]; then
		step "case $n: 4. txg N: truncate the file to $size (frees the cloned block 1)"
		run truncate -s "$size" $f || { WHY[$n]="truncate failed"; rc=1; }
	fi
	if [ $rc = 0 ]; then
		step "case $n: 5. txg N: write 8K of 0xcc at offset 128K (block 1)"
		[ "$size" = 0 ] && echo "(zfs-2.4.5 without the fix: the kernel BUGs in this write)"
		echo "# dd if=$D/pat-cc of=$f bs=$WS seek=16 count=1 conv=notrunc"
		timeout 60 dd if=$D/pat-cc of=$f bs=$WS seek=16 count=1 conv=notrunc status=none 2>$err
		local wrc=$?
		if [ -n "$(kbug)" ]; then
			echo "-> dd exit status $wrc; the kernel log says:"
			kbug | sed 's/^/   /'
			WHY[$n]="kernel BUG in the write after truncate to $size: $(kbug | head -1 | sed 's/^\[[^]]*\] *//')"
			st
			return 3
		fi
		if [ $wrc != 0 ] || [ -s $err ]; then
			echo "-> FAILED (exit $wrc): $(cat $err)"
			WHY[$n]="write after truncate to $size: $(sed 's/^dd: //; s/^[^:]*: //' $err | head -1)"
			rc=1
		else
			echo "-> ok"
		fi
	fi
	echo "-> txg $a is now: $(txg_st "$a") (S = still syncing during the clone, truncate and write)"
	st
	step "case $n: 6. let the sync finish, then read the file back"
	run zinject -c all >/dev/null; wait $sp
	run zpool sync $P
	echo "# od $f"
	show $f || { [ $rc = 0 ] && WHY[$n]="read after truncate to $size failed"; rc=1; }
	if [ $rc = 0 ] && ! cmp -s $f $D/expect-$n; then
		WHY[$n]="content differs: $(cmp $f $D/expect-$n 2>&1 | head -1)"; rc=1
	fi
	if [ "$size" = 0 ]; then
		echo "-> expected: 139264 bytes: zeros up to 131072, then 8192 bytes of 0xcc"
	else
		echo "-> expected: 139264 bytes: 131072 bytes of 0xaa, then 8192 bytes of 0xcc"
	fi
	st
	return $rc
}

declare -A RES
for c in "A $BS" "B 0"; do
	set -- $c
	for try in 1 2 3; do
		one "$1" "$2"; r=$?
		[ $r = 2 ] || break
	done
	RES[$1]=$r
	if [ $r = 3 ]; then
		echo
		echo "RESULT BUG: ${WHY[$1]}; case A (truncate to 128K): ${WHY[A]:-ok}"
		echo "(the pool may hang now: the writer died in the kernel; power the VM off)"
		exit 0
	fi
done

step "7. export, import, and read both files again (from disk)"
run zpool export $P && run zpool import -d $D $P || echo "-> export/import failed"
for n in A B; do
	echo "# od $M/file-$n"
	if ! show $M/file-$n; then
		WHY[$n]="${WHY[$n]:-read after import failed}"; RES[$n]=1
	elif ! cmp -s $M/file-$n $D/expect-$n; then
		WHY[$n]="${WHY[$n]:-content differs after import}"; RES[$n]=1
	fi
done
st
run zpool export $P

for n in A B; do [ "${RES[$n]}" = 2 ] && { echo "RESULT ERROR: case $n never got txg N-1 to stay syncing"; exit 2; }; done
if [ "${RES[A]}" = 1 ] || [ "${RES[B]}" = 1 ]; then
	echo "RESULT BUG: a block cloned and freed in the same txg as an older syncing write fails with EIO: case A (truncate to 128K): ${WHY[A]:-ok}; case B (truncate to 0): ${WHY[B]:-ok}"
else
	echo "RESULT OK: both cases wrote the block after the clone and truncate; the file reads back as expected before and after export/import, and the pool has no errors"
fi
