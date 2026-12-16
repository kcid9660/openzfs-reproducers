#!/bin/bash
# userland-arch.sh NAME OUTDIR: userland.sh for a userland of another
# architecture (userland.conf ARCH, e.g. aarch64), in that architecture's
# builder (under qemu-user).  userland.sh picks the shared libraries from
# `ldconfig -p` by its x86-64 tag; this runs a copy of it that matches the
# builder's own tag instead.  Nothing else differs: the runtime gives these
# VMs PCI 16550 ports, which Linux names ttyS0-ttyS2 as on x86_64
# (runtime/zfs-repro-qemu-aarch64), and the root is /dev/vda.
set -euo pipefail
IN=$(cd "$(dirname "$0")" && pwd)
case $(uname -m) in
aarch64) tag=AArch64 ;;
*) echo "userland-arch.sh: no support for $(uname -m)" >&2; exit 1 ;;
esac
W=$(mktemp -d /tmp/uarch.XXXXXX)
cp -p "$IN"/*.sh "$IN"/*.c "$W/" 2>/dev/null || true
[ -d "$IN/guest" ] && cp -pR "$IN/guest" "$W/"
sed -i "s|'\$1 == l \&\& /x86-64/ {|'\$1 == l \&\& /$tag/ {|" "$W/userland.sh"
grep -q "/$tag/ {" "$W/userland.sh" || { echo "userland-arch.sh: userland.sh's library filter changed; update this script" >&2; exit 1; }
exec bash "$W/userland.sh" "$@"
