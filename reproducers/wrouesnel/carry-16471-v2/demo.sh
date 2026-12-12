#!/bin/bash
# demo.sh -- enabling feature@project_quota on an existing pool.
#
# After `zpool upgrade`, the next mount of each filesystem runs an upgrade
# that dirties every object (dmu_objset_space_upgrade()), so every dnode
# block is rewritten.  That doesn't even account the objects to project 0:
# an object charged to the same project before and after is a net zero.
# So project 0 starts empty, and when an existing file later moves to
# another project, project 0 goes below zero: 16.0E.
# openzfs/zfs#16471 (@jsai20) skips the rewrite; the
# carry branch keeps that and charges the existing objects to project 0 in
# one step when the project accounting object is created (from the user
# totals, which every object is charged to alike), and still activates the
# feature at the remount.
#
# Image version of the ZTS tests upgrade/upgrade_projectquota_003_pos and
# _004_pos (branch carry-16471-v2).  Run as root:  /demo/demo.sh   about 40 s.
# What you will see: a pool created with feature@project_quota disabled,
# 5000 empty files and two 128 KiB files in a filesystem; `zpool upgrade`,
# unmount and mount; then
#   - the feature's state, and how many of the filesystem's dnode blocks
#     were rewritten since before the mount (zdb, block birth txg);
#   - `zfs projectspace` and `zfs userspace` totals: every object is
#     charged to a user and to a project, so they must be equal;
#   - the same after `zfs project -p 111 -s file1`.
#   unfixed: every dnode block rewritten, project 0 missing, then 16.0E
#     (18446744073709...): "RESULT BUG"
#   fixed: no dnode block rewritten, project totals equal the user totals
#     at every step, feature active: "RESULT OK"
set -u
pool=c16471
N=5000
disk=${DEMO_DISK:-}
if [ -z "$disk" ]; then
	d=/var/tmp/c16471; mkdir -p $d; rm -f $d/v0; truncate -s 1G $d/v0; disk=$d/v0
fi
fs=$pool/fs
mnt=/$fs
zpool destroy -f $pool 2>/dev/null
# the default cachefile: zdb finds the pool through it
mkdir -p /etc/zfs
zpool create -f -o feature@project_quota=disabled $pool $disk ||
    { echo "RESULT ERROR: could not create pool $pool"; exit 2; }
zfs create -o xattr=sa $fs || { echo "RESULT ERROR: zfs create failed"; exit 2; }
(cd $mnt && seq 1 $N | sed 's/^/f/' | xargs touch) ||
    { echo "RESULT ERROR: could not create files"; exit 2; }
dd if=/dev/urandom of=$mnt/file1 bs=65536 count=2 2>/dev/null
dd if=/dev/urandom of=$mnt/file2 bs=65536 count=2 2>/dev/null
zpool sync $pool
feat() { zpool get -H -o value feature@project_quota $pool; }
echo "# pool $pool: $fs with $N empty files, file1 and file2 (128 KiB each)"
echo "# feature@project_quota: $(feat)"

bugs=() bad=()
# totals LABEL: compare the project totals with the user totals
totals() {
	local label=$1 uu uo pu po big
	zpool sync $pool
	uu=$(zfs userspace -Hp -o used $fs | awk '{s += $1} END {printf "%.0f", s}')
	uo=$(zfs userspace -Hp -o objused $fs | awk '{s += $1} END {printf "%.0f", s}')
	pu=$(zfs projectspace -Hp -o used $fs | awk '{s += $1} END {printf "%.0f", s}')
	po=$(zfs projectspace -Hp -o objused $fs | awk '{s += $1} END {printf "%.0f", s}')
	echo
	echo "# $label: zfs projectspace -p $fs"
	zfs projectspace -p $fs | sed 's/^/  /'
	[ -n "$(zfs projectspace -H $fs)" ] || echo "  (no rows)"
	echo "  user totals: used=$uu objused=$uo; project totals: used=$pu objused=$po"
	big=$(zfs projectspace -Hp -o name,used,objused $fs | awk -v u=$uu -v o=$uo '$2 > u || $3 > o {print "project " $1}')
	if [ -n "$big" ]; then
		echo "  => BUG: $big is above the user totals: it went below zero"
		bugs+=("$label: $big underflowed")
	elif [ "$pu" != "$uu" ] || [ "$po" != "$uo" ]; then
		echo "  => BUG: the project totals don't match the user totals (objects not accounted to a project)"
		bugs+=("$label: project totals $pu/$po != user totals $uu/$uo")
	else
		echo "  => OK: project totals equal the user totals"
	fi
}

echo
echo "# zpool upgrade $pool; zfs unmount $fs; zfs mount $fs"
zfs unmount $fs
zpool upgrade $pool >/dev/null || { echo "RESULT ERROR: zpool upgrade failed"; exit 2; }
echo "  after zpool upgrade: feature@project_quota=$(feat)"
zfs snapshot $fs@before
txg=$(zfs get -Hp -o value createtxg $fs@before)
zfs mount $fs
for i in $(seq 60); do [ "$(feat)" = active ] && break; sleep 1; done
zpool sync $pool; zpool sync $pool
state=$(feat)
echo "  after the mount: feature@project_quota=$state"
counts=$(zdb -ddddd $fs 0 2>/dev/null | awk -v from=$txg '$2 == "L0" && match($0, / B=[0-9]+/) {
	t++; if (substr($0, RSTART + 3, RLENGTH - 3) + 0 > from) n++ } END {printf "%d %d\n", t, n}')
total=${counts% *} rewritten=${counts#* }
echo "  dnode blocks of $fs: $total, rewritten since txg $txg (before the mount): $rewritten"
if [ "${total:-0}" -lt 50 ]; then
	bad+=("zdb found only ${total:-0} dnode blocks")
elif [ "$rewritten" -gt $((total / 10)) ]; then
	echo "  => BUG: the upgrade rewrote $rewritten of $total dnode blocks"
	bugs+=("upgrade rewrote $rewritten/$total dnode blocks")
else
	echo "  => OK: the upgrade didn't rewrite the dnode blocks"
fi
if [ "$state" != active ]; then
	echo "  => unexpected: the feature is $state, not active, after the mount"
	bad+=("feature@project_quota $state after the mount")
fi

totals "after the upgrade"
echo
echo "# zfs project -p 111 -s $mnt/file1"
zfs project -p 111 -s $mnt/file1 || bad+=("zfs project failed")
totals "file1 in project 111"
echo
echo "# rm $mnt/file2 (written before the upgrade)"
rm $mnt/file2
totals "file2 removed"

echo
echo "# final state"
zpool get -H -o name,property,value feature@project_quota $pool
zfs projectspace $fs
zpool destroy -f $pool

echo
echo "SUMMARY: bug=${#bugs[@]} unexpected=${#bad[@]}"
if [ ${#bugs[@]} -gt 0 ]; then
	echo "RESULT BUG: ${bugs[*]}"; exit 1
elif [ ${#bad[@]} -gt 0 ]; then
	echo "RESULT ERROR: ${bad[*]}"; exit 2
else
	echo "RESULT OK: no dnode block rewritten, project 0 accounted, project totals equal the user totals at every step, feature active"; exit 0
fi
