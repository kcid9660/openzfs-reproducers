# lib.sh: helpers shared by the demo's steps (sourced by demo.sh)
D=/var/tmp/imap
LAST=
run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
st() { echo "# zpool status -v $1"; zpool status -v "$1" 2>&1 | sed 's/^/   /'; }
sum() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1 | grep . || echo "READ ERROR"; }
verifies() { dmesg | grep -c 'VERIFY.*failed'; }

# the DVAs (vdev:offset:asize) of every copy on zdb's block lines, up to the sizes
dvas() { sed 's/ [0-9a-f]*L\/[0-9a-f]*P.*//' | grep -oE '\b[0-9]+:[0-9a-f]+:[0-9a-f]+\b' | sort -u; }
# overwrite whole blocks on file $1; the DVAs come on stdin (4 MiB = the labels and boot block)
smash() {
	local v off size
	while IFS=: read -r v off size; do
		echo "   overwrite vdev $v offset 0x$off, 0x$size bytes"
		dd if=/dev/urandom of="$1" bs=512 conv=notrunc status=none \
		    seek=$(((0x$off + 4194304) / 512)) count=$((0x$size / 512))
	done
}
mapobj() { zdb -e -p "$1" -C "$2" 2>/dev/null | awk '/com.delphix:indirect_object/ { print $2; exit }'; }
# the MOS dnode block that holds object $3 of exported pool $2 in directory $1
dnblock() { zdb -e -p "$1" -dddddd "$2" 0 2>/dev/null | grep -E "^ *$(printf %x $(($3 / 32 * 16384))) +L0 " | head -1; }

# try DIR ARGS...: one import attempt, given 15 s.  HUNG=1 if it doesn't return
try() {
	local dir=$1 pid n=0 v0; shift; v0=$(verifies); HUNG=0
	echo; echo "# zpool import -d $dir $*"
	zpool import -d "$dir" "$@" >$D/out 2>&1 & pid=$!
	while kill -0 $pid 2>/dev/null && [ $n -lt 15 ]; do sleep 1; n=$((n + 1)); done
	if kill -0 $pid 2>/dev/null; then
		HUNG=1; sed 's/^/   /' $D/out
		echo "   -> still running after 15 s, state $(awk '/^State/ { print $2 }' /proc/$pid/status), stack:"
		grep -oE '(spl_panic|vdev_indirect[a-z_]*|spa_[a-z_]*|zfs_ioc_[a-z_]*)' /proc/$pid/stack | head -6 | sed 's/^/        /'
	else
		wait $pid; RC=$?; sed 's/^/   /' $D/out; echo "   -> exit status $RC"
	fi
	NEWV=$(($(verifies) - v0))
	[ $NEWV -eq 0 ] || dmesg | grep -E 'VERIFY.*failed|PANIC at' | tail -2 | sed 's/^/   kernel: /'
}
