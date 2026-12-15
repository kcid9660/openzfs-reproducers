#!/bin/bash
# demo.sh -- wrouesnel/fix-getfsuuid-vfs-backport (Linux).
# FS_IOC_GETFSUUID on a fresh pool, on a kernel that has super_set_uuid()
# but no VFS handler for the ioctl (Ubuntu 24.04 6.8.0-150 and later).
#
# getfsuuid is OpenZFS's ZTS helper (tests/zfs-tests/cmd/getfsuuid.c): it
# issues FS_IOC_GETFSUUID on a path and prints the 16-byte UUID in hex, then
# its two 64-bit halves in decimal.  For ZFS those halves are the pool GUID
# and the dataset GUID; it exits 2 on ENOTTY.
#
# First it asks ext4 / (the kernel's own answer: ENOTTY here, because this
# kernel's fs/ioctl.c has no FS_IOC_GETFSUUID case), then the pool's root
# dataset and a child dataset, and compares with `zpool get guid` and
# `zfs get guid`.
set -u
. /etc/demo-env 2>/dev/null
P=gfu
x() { echo "# $*"; "$@"; }
G=$(command -v getfsuuid) || { echo "RESULT ERROR: no getfsuuid helper"; exit 2; }

echo "=== FS_IOC_GETFSUUID ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build), kernel $(uname -r))"
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none $P $DEMO_DISK ||
    { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs create $P/child
x zpool status -v $P

declare -A OUT RC
ask() {	# NAME PATH
	echo "# getfsuuid $2"
	OUT[$1]=$($G "$2" 2>&1); RC[$1]=$?
	echo "    -> exit ${RC[$1]}: ${OUT[$1]}"
}
echo
ask ext4 /
ask root /$P
ask child /$P/child

pg=$(zpool get -Hp -o value guid $P)
rg=$(zfs get -Hp -o value guid $P)
cg=$(zfs get -Hp -o value guid $P/child)
echo
echo "# zpool guid $P:       $pg"
echo "# zfs guid $P:         $rg"
echo "# zfs guid $P/child:   $cg"

check() {	# NAME POOLGUID DSGUID
	set -- ${OUT[$1]} "$2" "$3"
	[ "${2:-}" = "$4" ] && [ "${3:-}" = "$5" ]
}
x zpool export $P
echo
if [ "${RC[root]}" = 2 ] || [ "${RC[child]}" = 2 ]; then
	echo "RESULT BUG: FS_IOC_GETFSUUID fails with ENOTTY on ZFS (root exit ${RC[root]}, child exit ${RC[child]}; ext4 / exit ${RC[ext4]})"
elif [ "${RC[root]}" = 0 ] && [ "${RC[child]}" = 0 ] &&
    check root "$pg" "$rg" && check child "$pg" "$cg"; then
	echo "RESULT OK: FS_IOC_GETFSUUID returns the pool and dataset GUIDs (root and child match zpool/zfs get guid; ext4 / exit ${RC[ext4]})"
else
	echo "RESULT ERROR: unexpected answer: root exit ${RC[root]} '${OUT[root]}', child exit ${RC[child]} '${OUT[child]}'"
	exit 2
fi
