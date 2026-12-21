#!/bin/sh
# leakcheck.sh: the -L script for the demo, a stand-in for
# tests/zfs-tests/callbacks/zfs_hygiene.py's process check. test-runner
# runs `leakcheck.sh record STATEFILE` and
# `leakcheck.sh check STATEFILE LABEL [PGID GROUPSTATEFILE]`. With a PGID it
# reports (and kills) the processes left in the test's process group, as
# zfs_hygiene.py's check_processes() does (pgrep -g PGID).
cmd=$1; label=${3:-}; pgid=${4:-}
[ "$cmd" = check ] && [ -n "$pgid" ] || exit 0
for s in /proc/[0-9]*/stat; do
	p=${s#/proc/}; p=${p%/stat}
	[ "$(awk '{print $5}' "$s" 2>/dev/null)" = "$pgid" ] || continue
	echo "$label: process $p left running in the test's process group $pgid: $(tr '\0' ' ' </proc/$p/cmdline)"
	kill "$p" 2>/dev/null
done
exit 0
