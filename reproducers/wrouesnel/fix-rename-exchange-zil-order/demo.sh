#!/bin/bash
# demo.sh -- bug #355: a plain rename(2) puts the renamed file's pending
# (not yet fsynced) writes into the ZIL ahead of the rename record, so after
# a crash the new name never points at data older than the rename.
# renameat2(2) RENAME_EXCHANGE and RENAME_WHITEOUT don't: once anything
# commits the ZIL (here an fsync of an unrelated file), a crash replays the
# rename but not the writes, and the names come back on the files' old data.
#
# Steps (zpool status -v at each step):
#   1. pool demo355 (run disk 1, log on run disk 2), files written and synced
#      to the main pool: version 1 of each
#   2. zpool freeze: from here on only the ZIL reaches disk, as after a crash
#   3. version 2 written to a, b, c and e, no fsync
#   4. renameat2: exchange a <-> b, whiteout c -> d, plain rename e -> f
#      (the control), then fsync(2) of the unrelated file "other"
#   5. crash: the pool's two disks copied to run disks 3+4 while it is
#      imported (the crash image); the copy imported, which replays the ZIL
#   6. every name after replay, next to what it held before the crash
#
# Builds:
#   bug  fix-rename-exchange-zil-order-r1223c~1 (master + the ZTS test)
#        -> "RESULT BUG: renameat2 exchange/whiteout lost unsynced data after replay: ..."
#   fix  fix-rename-exchange-zil-order-r1223c
#        -> "RESULT OK: data written before renameat2 exchange/whiteout survived replay"
# Run as root:  /demo/demo.sh       under a minute.
set -u
P=demo355 F=/demo355/fs

run() { echo "# $*"; "$@"; }
st() { echo; echo "## zpool status -v $P"; zpool status -v $P | sed 's/^/   /'; echo; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
# what a name holds: its contents, "(whiteout)" or "(no such file)"
holds() {
	if [ -c "$F/$1" ]; then echo "(whiteout $(stat -c %t:%T "$F/$1"))"
	elif [ -f "$F/$1" ]; then cat "$F/$1"
	else echo "(no such file)"; fi
}
table() { # title, then name=expected ...
	echo "-> $1"
	printf '   %-6s %-22s %s\n' name holds expected
	shift
	for ne in "$@"; do
		n=${ne%%=*} e=${ne#*=} h=$(holds ${ne%%=*})
		[ "$h" = "$e" ] && m="" || m="   <-- WRONG"
		printf '   %-6s %-22s %s%s\n' "$n" "$h" "$e" "$m"
	done
}

read -r -a V <<< "${DEMO_DISKS:-}"
[ ${#V[@]} -ge 4 ] || die "needs 4 run disks (DEMO_DISKS='${DEMO_DISKS:-}')"
zpool destroy -f $P 2>/dev/null

step "1. pool $P: ${V[0]}, log ${V[1]}; version 1 of each file, synced"
run zpool create -f $P ${V[0]} log ${V[1]} || die "could not create $P"
run zfs create -o compression=off $P/fs || die "could not create $P/fs"
for n in a b c e f; do echo "$n v1" > $F/$n; done
echo other > $F/other
echo "# echo 'NAME v1' > $F/NAME   for a b c e f"
echo "# dd if=/dev/zero of=$F/sync bs=1 count=1 conv=fsync   (start the ZIL)"
dd if=/dev/zero of=$F/sync bs=1 count=1 conv=fdatasync,fsync status=none
run zpool sync $P
table "on disk now (written by a txg)" a="a v1" b="b v1" c="c v1" e="e v1" f="f v1"
st

step "2. freeze the pool: only the ZIL reaches disk from here on"
run zpool freeze $P || die "zpool freeze failed"
st

step "3. version 2 of a, b, c and e: written, NOT fsynced"
for n in a b c e; do echo "# echo '$n v2' > $F/$n"; echo "$n v2" > $F/$n; done

step "4. renames, then fsync(2) of an unrelated file"
echo "   exchange (the swap idiom), whiteout (overlayfs), plain rename (control):"
run /demo/rx exchange $F/a $F/b || die "RENAME_EXCHANGE failed"
run /demo/rx whiteout $F/c $F/d || die "RENAME_WHITEOUT failed"
run /demo/rx rename $F/e $F/f || die "rename failed"
echo "-> the fsync commits the ZIL, rename records included.  A plain rename"
echo "   puts the renamed file's pending writes in the log ahead of its record."
echo "other v2" > $F/other
run /demo/rx fsync $F/other || die "fsync failed"
table "what the names hold now, before the crash" \
	a="b v2" b="a v2" c="(whiteout 0:0)" d="c v2" e="(no such file)" f="e v2"
st

step "5. crash: copy the disks of the imported pool, import the copy (ZIL replay)"
echo "# dd if=${V[0]} of=${V[2]}; dd if=${V[1]} of=${V[3]}   (iflag=direct, the crash image)"
dd if=${V[0]} of=${V[2]} bs=1M iflag=direct oflag=direct status=none || die "copy failed"
dd if=${V[1]} of=${V[3]} bs=1M iflag=direct oflag=direct status=none || die "copy failed"
echo "-> the original pool is now done with (exported); only the copy goes on"
run zpool export $P || die "export failed"
run zpool import -f -d ${V[2]} -d ${V[3]} $P || die "import of the crash image failed"
st

step "6. after replay: what each name holds"
table "after the crash (expected = what it held before the crash)" \
	a="b v2" b="a v2" c="(whiteout 0:0)" d="c v2" e="(no such file)" f="e v2"
bad=() ctl=ok
chk() { [ "$(holds $1)" = "$2" ] || bad+=("$1='$(holds $1)' (expected '$2')"); }
chk a "b v2"; chk b "a v2"; chk c "(whiteout 0:0)"; chk d "c v2"
{ [ "$(holds e)" = "(no such file)" ] && [ "$(holds f)" = "e v2" ]; } || ctl=bad
st
run zpool export $P

if [ $ctl != ok ]; then
	echo "-> the plain rename (control) did not come back as written: f='$(holds f)'"
	echo "RESULT ERROR: plain rename control lost data after replay"
	exit 0
fi
echo "-> plain rename e -> f: f holds 'e v2' after replay (control OK)"
if [ ${#bad[@]} -gt 0 ]; then
	echo "-> the exchange and whiteout records were replayed (the names moved),"
	echo "   but the writes made before them were not: the names hold version 1"
	echo "   (zpool status shows no errors: nothing flags it)"
	echo "RESULT BUG: renameat2 exchange/whiteout lost unsynced data after replay: ${bad[*]}; plain rename kept it"
	exit 0
fi
echo "-> every name holds what it held before the crash"
echo "RESULT OK: data written before renameat2 exchange/whiteout survived replay (exchange a<->b, whiteout c->d, plain rename e->f)"
