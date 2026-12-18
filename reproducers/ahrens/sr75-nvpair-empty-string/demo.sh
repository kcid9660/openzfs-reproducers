#!/bin/bash
# demo.sh -- nvlist_unpack() reads past the end of a native-encoded string
# pair that has no value bytes (openzfs/zfs#20324).
#
# i_get_value_size() took a max_size of 0 to mean "no limit".  For a native
# string pair that ends right after its name, the decoder passes the size of
# the value region, 0, so strnlen() runs on past the end of the pair until it
# finds a NUL.  The unpack then fails with EFAULT, or, when no NUL comes
# before an unmapped page, the read faults.  #20324 makes i_get_value_size()
# always obey max_size.
#
# /demo/nvunpack runs the checks of the PR's libzfs_nvlist_unterminated
# against this build's libnvpair: each damaged list must unpack with EFAULT,
# with every unpack buffer ending where an unmapped page begins.
#
# Builds:
#   bug  openzfs/zfs master (the PR's merge base)
#        -> "RESULT BUG: unpacking a string pair with no value bytes ..."
#   fix  ahrens/zfs sr75-nvpair-empty-string (the head of #20324)
#        -> "RESULT OK: every damaged list ..."
# Run as root:  /demo/demo.sh       a few seconds.
set -u
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }

[ -n "${DEMO_BUILD:-}" ] && echo "build: $DEMO_BUILD"
echo "kernel $(uname -r), zfs $(cat /sys/module/zfs/version 2>/dev/null)"
[ -f /zfs/build.txt ] && echo "build commit: $(cat /zfs/build.txt)"
lib=$(find /zfs -name 'libnvpair.so.3' 2>/dev/null | head -1)
[ -n "$lib" ] || { echo "RESULT ERROR: no libnvpair.so.3 on the build disk"; exit 2; }
echo "libnvpair: $lib"

step "native-packed nvlists, damaged, unpacked with nvlist_xunpack()"
/demo/nvunpack "$lib"
rc=$?
echo
case $rc in
0) echo "RESULT OK: every damaged list was rejected with EFAULT (14), with no read past the end of the pair" ;;
1) echo "RESULT BUG: unpacking a string pair with no value bytes did not fail cleanly with EFAULT (see above)" ;;
3) echo "RESULT ERROR: an unterminated string (case 1 or 2) was not rejected with EFAULT" ;;
*) echo "RESULT ERROR: nvunpack exited $rc" ;;
esac
