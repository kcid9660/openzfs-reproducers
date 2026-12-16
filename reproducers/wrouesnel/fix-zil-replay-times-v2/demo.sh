#!/bin/bash
# demo.sh -- after a crash, ZIL replay gives the directory of a new file,
# directory or symbolic link the time of the replay as its mtime and ctime.
#
# Creating an entry stamps its directory with the current time. The create
# record in the ZIL carries the new object's creation time (lr_crtime), and
# replay recreates the object with it, but zfs_link_create() stamps the
# directory again with the time of the replay. So fsynced directory times
# jump forward after a crash. The fix (branch fix-zil-replay-times-v2) gives
# the directory the new object's creation time in the first place, so
# replay reproduces it exactly.
#
# Image version of the ZTS test slog/slog_replay_fs_times. Run as root:
# /demo/demo.sh    about 15 s.
# What you will see: a pool frozen with `zpool freeze` (nothing reaches the
# disk except the intent log, as after a crash), three directories in which
# a file, a directory and a symbolic link are created a second apart, the
# directories' mtime and ctime before the crash, then an export and an
# import, which replays the log, and the times after it.
#   unfixed: each directory's times are now the time of the import:
#     "RESULT BUG"
#   fixed: every time is the same as before: "RESULT OK"
set -u
pool=x391
disk=${DEMO_DISK:-}
if [ -z "$disk" ]; then
	d=/var/tmp/x391; mkdir -p $d; rm -f $d/v0; truncate -s 1G $d/v0; disk=$d/v0
fi
fs=/$pool/fs
zpool destroy -f $pool 2>/dev/null
zpool create -f -o cachefile=none $pool $disk ||
    { echo "RESULT ERROR: could not create pool $pool"; exit 2; }
zfs create $pool/fs || { echo "RESULT ERROR: could not create $pool/fs"; exit 2; }
mkdir $fs/d_file $fs/d_dir $fs/d_link
# a synchronous write first, so the dataset has an intent log header
dd if=/dev/zero of=$fs/sync bs=1 count=1 conv=fsync 2>/dev/null
zpool sync $pool
zpool freeze $pool || { echo "RESULT ERROR: zpool freeze failed"; exit 2; }
echo "# pool $pool frozen: from here on only the intent log is written"
zpool status -v $pool

sleep 1; : > $fs/d_file/file
sleep 1; mkdir $fs/d_dir/dir
sleep 1; ln -s target $fs/d_link/link
echo
echo "# created d_file/file, d_dir/dir and d_link/link, a second apart"
show() { for o in d_file d_dir d_link; do stat -c "  %n  mtime %.9Y  ctime %.9Z" $fs/$o | sed "s|$fs/||"; done; }
echo "# directory times before the crash:"
show | tee /tmp/x391.before
echo "# intent log records:"
zdb -iv $pool/fs 2>/dev/null | grep -E 'TX_(CREATE|MKDIR|SYMLINK)' | sed 's/^/  /'

sleep 2
echo
echo "# export and import: the import replays the intent log"
zfs unmount $pool/fs && zpool export $pool ||
    { echo "RESULT ERROR: export failed"; exit 2; }
zpool import -f -o cachefile=none -d "$(dirname $disk)" $pool ||
    { echo "RESULT ERROR: import failed"; exit 2; }
zpool status -v $pool
echo "# directory times after the replay:"
show | tee /tmp/x391.after
[ -f $fs/d_file/file ] && [ -d $fs/d_dir/dir ] && [ -L $fs/d_link/link ] ||
    { echo "RESULT ERROR: a replayed entry is missing"; exit 2; }

changed=$(paste -d'|' /tmp/x391.before /tmp/x391.after | awk -F'|' '$1 != $2 {split($1, a, " "); printf "%s ", a[1]}')
zpool destroy -f $pool
echo
if [ -n "$changed" ]; then
	echo "RESULT BUG: replay moved the mtime and ctime of ${changed}to the time of the import"; exit 1
else
	echo "RESULT OK: every directory kept its mtime and ctime through the replay"; exit 0
fi
