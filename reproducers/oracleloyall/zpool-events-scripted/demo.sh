#!/bin/bash
# demo.sh -- openzfs/zfs#17134, fixed by #20308 (@oracleloyall):
# `zpool events -vH` should be scripted output (no header, tab-separated),
# but the -v payload ignores -H.
#
# A pool on the run disk; a user property set (a history event with
# string members) and checksum errors injected on reads (ereports with an
# embedded "detector" nvlist and uint64 arrays). Then the payload of
# `zpool events -vH` is checked line by line: every line after an event's
# "<time><TAB><class>" line must be "<name><TAB><value>" (exactly one tab,
# no indentation, no " = ", no double-quoted value, no nvlist markers),
# and the detector's members must appear as detector.<member>.
set -u
. /etc/demo-env 2>/dev/null
P=r20308
D=${DEMO_DISK:?}
x() { echo "# $*"; "$@"; }
echo "=== openzfs/zfs#17134: zpool events -vH payload ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null))"
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none $P $D || { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs set com.example:note="scripted output" $P
dd if=/dev/urandom of=/$P/f bs=128k count=8 status=none
x zpool sync $P
x zpool export $P
x zpool import -d $D $P || { echo "RESULT ERROR: import failed"; exit 2; }
x zpool events -c >/dev/null
echo 3 > /proc/sys/vm/drop_caches
x zfs set com.example:note="scripted output" $P
x zinject -t data -e checksum -f 100 /$P/f
echo "# cat /$P/f: $(cat /$P/f 2>&1 >/dev/null | head -1)"
x zinject -c all >/dev/null
x zpool sync $P
sleep 1
OUT=/tmp/ev-vH.txt
zpool events -vH $P > $OUT
echo
echo "# zpool events -H (one line per event):"
zpool events -H $P | head -8
echo
echo "# zpool events -vH, first checksum event (tabs shown as <TAB>):"
awk 'BEGIN{RS=""} /ereport.fs.zfs.checksum/ {print; exit}' $OUT | sed 's/\t/<TAB>/g' | head -40
echo
# Classify payload lines (non-empty lines that are not an event's first line)
awk '
  /^$/ { first=1; next }
  first { first=0; events++; next }
  { payload++
    if ($0 ~ /^[ \t]/) indented++
    if ($0 ~ / = /) eq++
    if ($0 ~ /(embedded nvlist)|^[ \t]*\(end /) markers++
    n = gsub(/\t/, "\t"); if (n != 1) badtabs++
    split($0, kv, "\t"); if (kv[2] ~ /^"/) quoted++
    if (kv[1] ~ /^detector\./) det++
  }
  END { printf "events=%d payload_lines=%d indented=%d name_eq_value=%d nvlist_markers=%d not_one_tab=%d quoted_values=%d detector_members=%d\n",
        events, payload, indented, eq, markers, badtabs, quoted, det }
' first=1 $OUT | tee /tmp/ev-summary.txt
x zpool status -v $P
x zpool export $P
s=$(cat /tmp/ev-summary.txt)
get() { echo "$s" | tr ' ' '\n' | sed -n "s/^$1=//p"; }
if [ "$(get events)" = 0 ] || [ "$(get payload_lines)" = 0 ]; then
	echo "RESULT ERROR: no events with a payload ($s)"; exit 2
fi
grep -q 'ereport.fs.zfs.checksum' $OUT || { echo "RESULT ERROR: no checksum ereport generated"; exit 2; }
bad=$(( $(get indented) + $(get name_eq_value) + $(get nvlist_markers) + $(get not_one_tab) + $(get quoted_values) ))
if [ "$bad" -gt 0 ]; then
	echo "RESULT BUG: zpool events -vH payload not scripted: of $(get payload_lines) payload lines, $(get indented) indented, $(get name_eq_value) 'name = value', $(get nvlist_markers) nvlist markers, $(get not_one_tab) without exactly one tab, $(get quoted_values) quoted"
elif [ "$(get detector_members)" -gt 0 ]; then
	echo "RESULT OK: zpool events -vH payload scripted: $(get payload_lines) payload lines, each name<TAB>value; $(get detector_members) detector.* members"
else
	echo "RESULT ERROR: payload looks scripted but no detector.* members ($s)"; exit 2
fi
