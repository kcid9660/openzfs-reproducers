#!/bin/bash
# systemd-units.sh OUT REPO SHA [CONFIGURE...]   (a target's builder; called by a
# reproducer's payload.sh for BASE='systemd', docs/systemd-base.md)
# Builds what an install of that OpenZFS commit puts in the boot path and the
# standard build disk doesn't have, from that commit's own files:
#   OUT/root/usr/lib/systemd/{system,system-preset,system-generators}
#   OUT/root/usr/lib/udev/rules.d (69-vdev, 60-zvol, 90-zfs) and its helpers
#   OUT/root/usr/lib/modules-load.d/zfs.conf  OUT/root/usr/sbin/mount.zfs
#   OUT/root/usr/libexec/zfs/zed.d  OUT/kernel.txt  OUT/source.txt
# PATCH=FILE: a patch applied to the commit first (a proposed change that is
# on no branch); it is copied to OUT/.
set -euo pipefail
O=${1:?out} REPO=${2:?repo} SHA=${3:?sha}; shift 3
. /kernel/env
# kept by commit, patch, configuration and this script: reproducers of the same
# branch share the build
C=; [ -d /work ] && C=/work/cache/units/$SHA-$KERNEL-$({ cat "$0"; [ -z "${PATCH:-}" ] || cat "$PATCH"; echo "$*"; } | sha256sum | cut -c1-16)
[ -n "$C" ] && [ -f "$C/kernel.txt" ] && { echo "units: cached"; cp -a "$C/." "$O/"; exit 0; }
W=$(mktemp -d /tmp/units.XXXXXX); mkdir -p "$O/root"
cd "$W"; git init -q src; cd src
git fetch -q --depth 1 "$REPO" "$SHA"; git -c advice.detachedHead=false checkout -q FETCH_HEAD
[ -z "${PATCH:-}" ] || { git apply "$PATCH"; cp "$PATCH" "$O/"; }
sh autogen.sh >"$W/log" 2>&1
./configure --prefix=/usr --sbindir=/usr/sbin --sysconfdir=/etc --localstatedir=/var --with-config=user --enable-systemd \
    --with-systemdunitdir=/usr/lib/systemd/system --with-systemdpresetdir=/usr/lib/systemd/system-preset \
    --with-systemdmodulesloaddir=/usr/lib/modules-load.d --with-systemdgeneratordir=/usr/lib/systemd/system-generators \
    --with-udevdir=/usr/lib/udev --with-mounthelperdir=/usr/sbin "$@" >>"$W/log" 2>&1 || { tail -30 "$W/log"; exit 1; }
make -s -j"${MAKEJOBS:-$(nproc)}" >>"$W/log" 2>&1 || { grep -iE 'error' "$W/log" | tail -20; exit 1; }
make -s install DESTDIR="$W/stage" >>"$W/log" 2>&1 || { tail -20 "$W/log"; exit 1; }
S=$W/stage
for f in usr/lib/systemd usr/lib/udev usr/lib/modules-load.d usr/libexec/zfs/zed.d usr/sbin/mount.zfs; do
	mkdir -p "$O/root/${f%/*}"; cp -a "$S/$f" "$O/root/$f"
done
find "$O/root" -type f -exec sh -c 'head -c4 "$1" | grep -q ELF && strip --strip-unneeded "$1"' _ {} \;
ls "$O/root/usr/lib/systemd/system" | grep -q zfs-import-cache.service || { echo "no systemd units in this build" >&2; exit 1; }
echo "$KERNEL" >"$O/kernel.txt"
{ echo "commit: ${REPO%.git}/commit/$SHA"; [ -z "${PATCH:-}" ] || echo "plus:   ${PATCH##*/} (in this directory)"; } >"$O/source.txt"
[ -z "$C" ] || { mkdir -p "${C%/*}"; rm -rf "$C.tmp"; cp -a "$O" "$C.tmp"; rm -rf "$C"; mv "$C.tmp" "$C"; }
cd /; rm -rf "$W"
