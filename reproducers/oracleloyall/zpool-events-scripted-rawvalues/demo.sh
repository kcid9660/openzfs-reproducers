#!/bin/bash
# demo.sh -- openzfs/zfs#20308 (@oracleloyall) review finding: in scripted
# mode (`zpool events -vH`) each payload member is meant to be one
# "name<TAB>value" line ("split each line at the first tab", the PR's
# zpool-events(8) text).  String values are printed raw, so a value that
# contains a newline and a tab breaks that: a user property set to
# "line1<NEWLINE>line2<TAB>tabbed" is recorded in a history event, and its
# history_internal_str prints as two lines, the second of which parses as a
# member named "line2" with the value "tabbed".
#
# RESULT BUG:  a payload line "line2<TAB>tabbed" appears (a fake member).
# RESULT OK:   the value is escaped or otherwise kept on one line.
set -u
. /etc/demo-env 2>/dev/null
P=r20308raw
D=${DEMO_DISK:?}
x() { echo "# $*"; "$@"; }
echo "=== openzfs/zfs#20308 review: raw string values in zpool events -vH ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null))"
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none $P $D || { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zpool events -c >/dev/null
VAL=$'line1\nline2\ttabbed'
echo "# zfs set \$'com.example:note=line1\\nline2\\ttabbed' $P"
zfs set "com.example:note=$VAL" $P || { echo "RESULT ERROR: zfs set refused the value"; exit 2; }
echo "# zfs get -H -o value com.example:note $P | sed 's/\\t/<TAB>/g'   (the value as stored):"
zfs get -H -o value com.example:note $P | sed 's/\t/<TAB>/g; s/^/    /'
x zpool sync $P
sleep 1
OUT=/tmp/ev-vH.txt
zpool events -vH $P > $OUT
echo
echo "# zpool events -vH $P, the history event (tabs shown as <TAB>):"
awk 'BEGIN{RS=""} /history_internal_str/ {print; exit}' $OUT | sed 's/\t/<TAB>/g; s/^/    /'
echo
echo "# the history event parsed as the man page says (split each line at the first tab):"
awk 'BEGIN{RS=""; FS="\n"} /history_internal_str/ {
	for (i = 2; i <= NF; i++) { t = index($i, "\t"); if (t) printf "    member %-24s = \"%s\"\n", substr($i, 1, t-1), substr($i, t+1) }
	exit }' $OUT | tee /tmp/parsed.txt
x zpool status -v $P
x zpool export $P
grep -q 'history_internal_str' $OUT || { echo "RESULT ERROR: no history event with history_internal_str"; exit 2; }
if grep -q "^line2	tabbed\$" $OUT; then
	echo "RESULT BUG: zpool events -vH value with a newline and a tab: history_internal_str is cut at the newline and the line 'line2<TAB>tabbed' parses as a member named 'line2' (value 'tabbed')"
else
	echo "RESULT OK: the newline/tab value stayed on its member's line"
fi
