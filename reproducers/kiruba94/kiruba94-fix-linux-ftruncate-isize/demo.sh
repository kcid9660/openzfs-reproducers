#!/bin/bash
# demo.sh -- openzfs/zfs#20271 / #20329 (@kiruba94): on Linux, an extending
# ftruncate(2) or truncate(2) that fails (here with EDQUOT) still sets the
# VFS file size.  stat(2) then reports the size that was refused, while
# read(2) stops at the old end of the file, until the inode is evicted.
#
# Steps (as the PR's truncate_quota test, up to the refused truncates):
#   1. a dataset with quota=64M, compression off; an empty file and a
#      1024-byte file
#   2. fill the dataset to its quota
#   3. extending ftruncate(2) and truncate(2) on both files: each must fail
#      with EDQUOT; after each, compare st_size with the bytes read(2)
#      returns, then again after `zpool sync`
# Builds:
#   repro: master (the PR's base) -> st_size is the refused size, read(2)
#          returns the old size, "RESULT BUG"
#   fixed: the PR head -> st_size and read(2) both stay at the old size,
#          "RESULT OK"
set -u
. /etc/demo-env 2>/dev/null
P=trq
DISK=${DEMO_DISK:-/dev/vdd1}
x() { echo "# $*"; "$@"; }
status() { echo "# zpool status -v $P"; zpool status -v $P; }
bad=0
# check FILE WANT: st_size and the bytes read(2) returns must both be WANT
check() {
	local f=$1 want=$2 st rd
	st=$(stat -c %s "$f")
	rd=$(dd if="$f" bs=65536 2>/dev/null | wc -c)
	if [ "$st" = "$want" ] && [ "$rd" = "$want" ]; then
		printf '   %-28s st_size %-6s read(2) %-6s ok\n' "${f##*/}:" "$st" "$rd"
	else
		printf '   %-28s st_size %-6s read(2) %-6s WRONG (expected %s for both)\n' "${f##*/}:" "$st" "$rd" "$want"
		bad=$((bad + 1))
	fi
}
# refuse FILE SIZE MODE: an extending truncate that must fail with EDQUOT
refuse() {
	local f=$1 sz=$2 how=$3 out rc
	echo "# truncate_ext $how $sz ${f##*/}"
	out=$(/demo/truncate_ext "$how" "$sz" "$f" 2>&1); rc=$?
	echo "   $out"
	if [ $rc -ne 1 ]; then
		echo "   (expected the truncate to fail with EDQUOT; rc=$rc)"
		bad=$((bad + 1))
	fi
}

echo "=== openzfs/zfs#20271: st_size after a refused extending truncate ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null))"
zpool destroy -f $P 2>/dev/null
echo; echo "----- 1. pool, a dataset with a 64M quota, an empty file and a 1024-byte file"
x zpool create -f $P "$DISK" || { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs create -o quota=64M -o compression=off $P/q || { echo "RESULT ERROR: zfs create failed"; exit 2; }
M=/$P/q
x touch $M/empty
x dd if=/dev/zero of=$M/small bs=1024 count=1 status=none
x zpool sync $P
check $M/empty 0
check $M/small 1024

echo; echo "----- 2. fill the dataset to its quota"
echo "# dd if=/dev/zero of=$M/fill1 bs=1M; zpool sync; dd if=/dev/zero of=$M/fill2 bs=4k; zpool sync"
dd if=/dev/zero of=$M/fill1 bs=1M status=none 2>/dev/null
zpool sync $P
dd if=/dev/zero of=$M/fill2 bs=4k status=none 2>/dev/null
zpool sync $P
x zfs get -Hp -o property,value quota,used,available $P/q

echo; echo "----- 3. extending truncates refused with EDQUOT: st_size vs read(2)"
refuse $M/empty 40512 ftruncate;  check $M/empty 0
refuse $M/empty 40512 truncate;   check $M/empty 0
refuse $M/small 65536 ftruncate;  check $M/small 1024
refuse $M/small 65536 truncate;   check $M/small 1024
echo "# zpool sync $P"; zpool sync $P
check $M/empty 0
check $M/small 1024

echo; echo "----- end state"
x ls -l $M/empty $M/small
status
zpool export $P
if [ $bad -eq 0 ]; then
	echo "RESULT OK: every refused extending truncate left st_size and read(2) at the old size, before and after zpool sync"
else
	echo "RESULT BUG: $bad check(s) wrong: after a refused extending truncate, st_size is not the size read(2) returns (see WRONG above)"
fi
