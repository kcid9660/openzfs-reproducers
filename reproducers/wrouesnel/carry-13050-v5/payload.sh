#!/bin/bash
# payload.sh PART OUTDIR [REPO SHA CONFIGURE...]   (the target's builder, root)
# The build-time payload of wrouesnel/carry-13050-v5 (docs/reproducer-format.md,
# "Payloads"), made in the ubuntu24 builder (Ubuntu 24.04 at the base's
# snapshot).  Adapted from wrouesnel/fix-initramfs-libcurl-symlink's.
#   common   OUTDIR/root: an Ubuntu 24.04 root file system (apt-get + dpkg-deb -x of a few
#            packages, unpacked) with Linux-PAM (libpam-modules) and
#            pamtester.  The demo runs pamtester in a chroot of it.
#   repro | fixed   one OpenZFS userland build (REPO@SHA, configure
#            CONFIGURE), configured the way Debian and Ubuntu package it
#            (--prefix=/usr, libpam0g-dev installed so pam_zfs_key is
#            built) and installed into OUTDIR/root (to be layered over
#            common's root): zpool, zfs, the libraries and pam_zfs_key.so.
#            OUTDIR/build/summary.txt is the build's record.
# OUTDIR/SOURCES.txt says what went in.
set -euo pipefail
PART=${1:?part} O=${2:?outdir}
J=${MAKEJOBS:-$(nproc)}
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retry $i: $*" >&2; sleep $((i * 15)); done; return 1; }
mkdir -p "$O"
W=$(mktemp -d /tmp/payload.XXXXXX)
SNAP=$(sed -n 's/^APT::Snapshot "\(.*\)";/\1/p' /etc/apt/apt.conf.d/50snapshot)
[ -n "$SNAP" ] || { echo "no APT::Snapshot in the builder" >&2; exit 1; }

# usr-merge: Ubuntu 24.04's /lib, /bin and /sbin are links into /usr, and an
# install tree layered over it must not have them as directories
usrmerge() {
	local r=$1 d
	for d in lib lib64 bin sbin; do
		[ -d "$r/$d" ] && [ ! -L "$r/$d" ] || continue
		mkdir -p "$r/usr/$d"; cp -a "$r/$d/." "$r/usr/$d/"; rm -rf "${r:?}/$d"
	done
}

if [ "$PART" = common ]; then
	retry apt-get update -qq
	R=$O/root; mkdir -p "$R"
	# The packages and their whole dependency closure (apt with an empty dpkg
	# status, so nothing counts as installed), unpacked with dpkg-deb -x: a
	# rootless builder can't run debootstrap (mknod, mounts), and nothing
	# here needs maintainer scripts.  Basic tools, the runtime libraries of
	# zpool/zfs (libtirpc, OpenSSL, libudev, libblkid, libuuid, zlib),
	# libcurl, Linux-PAM and pamtester.
	PKGS='base-files bash coreutils dash debianutils diffutils findutils grep gzip hostname
	    libc-bin libc6 mawk sed tar util-linux zstd cpio kmod klibc-utils
	    libpam0g libpam-modules libpam-modules-bin pamtester libcurl4t64 libtirpc3t64 libssl3t64 libudev1
	    libblkid1 libuuid1 zlib1g libgcc-s1'
	A=$W/apt; mkdir -p "$A/archives/partial"; : >"$A/status"
	# shellcheck disable=SC2086
	retry apt-get -q -y --no-install-recommends -o Dir::State::status="$A/status" \
	    -o Dir::Cache::archives="$A/archives" -o Debug::NoLocking=1 --download-only install $PKGS \
	    >"$W/apt.log" 2>&1 || { tail -30 "$W/apt.log"; exit 1; }
	for d in "$A"/archives/*.deb; do
		dpkg-deb -x "$d" "$R"
		dpkg-deb -f "$d" Package Version Source | tr '\n' ' '; echo
	done | sort >"$W/debs.txt"
	# merged /usr, as an installed Ubuntu 24.04 has it
	usrmerge "$R"
	for d in lib lib64 bin sbin; do [ -d "$R/usr/$d" ] && ln -s "usr/$d" "$R/$d"; done
	mkdir -p "$R"/etc "$R"/tmp "$R"/boot "$R"/var/tmp "$R"/run; chmod 1777 "$R/tmp" "$R/var/tmp"
	rm -rf "$R"/usr/share/doc "$R"/usr/share/man "$R"/usr/share/info "$R"/usr/share/locale \
	    "$R"/usr/share/zoneinfo "$R"/usr/share/lintian
	: >"$R/etc/machine-id"
	# what the packages' maintainer scripts would have made
	printf 'root:x:0:0:root:/root:/bin/bash\n' >"$R/etc/passwd"
	printf 'root:x:0:\n' >"$R/etc/group"
	echo zfsdemo >"$R/etc/hostname"
	ls -l "$R/usr/bin/pamtester" "$R/usr/lib/x86_64-linux-gnu/security/pam_permit.so"
	{
		echo "Ubuntu 24.04 root file system for the pamtester chroot (packages unpacked with dpkg-deb -x,"
		echo "https://snapshot.ubuntu.com/ubuntu/$SNAP). Packages: NAME VERSION SOURCE"
		echo "(sources: https://snapshot.ubuntu.com/ubuntu/$SNAP/pool/):"
		sed 's/^/  /' "$W/debs.txt"
	} >"$O/SOURCES.txt"
	du -sh "$R" | sed 's/^/common root: /'
	rm -rf "$W"; exit 0
fi

REPO=${3:?repo} SHA=${4:?sha}; shift 4
CONF=("$@")
# pam_zfs_key is built only when the PAM headers are there
retry apt-get update -qq && retry apt-get install -qq -y --no-install-recommends libpam0g-dev >/dev/null
git init -q "$W/zsrc"
(cd "$W/zsrc" && git remote add origin "$REPO" && retry git fetch -q --filter=blob:none origin "$SHA" &&
    git -c advice.detachedHead=false checkout -q "$SHA" && sh autogen.sh >/dev/null 2>&1)
D=$O/root B=$O/build; mkdir -p "$D" "$B"
cd "$W/zsrc"
./configure --prefix=/usr --sysconfdir=/etc --localstatedir=/var --with-config=user \
    --disable-pyzfs --disable-sysvinit --enable-pam "${CONF[@]}" >"$W/conf.log" 2>&1 || { tail -40 "$W/conf.log"; exit 1; }
make -j"$J" >"$W/make.log" 2>&1 || { grep -E 'error|Error' "$W/make.log" | head -40; exit 1; }
make install DESTDIR="$D" >"$W/inst.log" 2>&1 || { tail -30 "$W/inst.log"; exit 1; }
{
	echo "openzfs: ${REPO%.git}@$SHA"
	echo "         $(git log -1 --format='%h %s')"
	echo "         configure --prefix=/usr --with-config=user ${CONF[*]:-}"
	echo "         $(grep -m1 'pam_modules.h' "$W/conf.log")"
	echo "pam:     $(cd "$D" && find . -name pam_zfs_key.so | sed 's|^\.||')"
} >"$B/summary.txt"
M=$(find "$D" -name pam_zfs_key.so | head -1); [ -n "$M" ] || { echo "pam_zfs_key.so was not built" >&2; grep -i pam "$W/conf.log" >&2; exit 1; }
usrmerge "$D"
# userland only: no test suite, headers, static libraries, docs; programs stripped
rm -rf "$D"/usr/share/zfs/zfs-tests "$D"/usr/share/zfs/runfiles "$D"/usr/share/zfs/test-runner \
    "$D"/usr/share/zfs/zfs-tests.sh "$D"/usr/include "$D"/usr/share/{doc,man,info} \
    "$D"/usr/lib/pkgconfig "$D"/usr/share/pkgconfig "$D"/usr/src
find "$D" \( -name '*.a' -o -name '*.la' \) -delete
find "$D" -type f \( -perm -u+x -o -name '*.so*' \) -exec sh -c 'for f; do head -c4 "$f" | grep -q ELF && strip --strip-unneeded "$f" 2>/dev/null; done; true' sh {} +
cd /; rm -rf "$W"
cat "$B/summary.txt"
echo "OpenZFS ${REPO%.git}/commit/$SHA, userland built on Ubuntu 24.04 (CDDL-1.0), unmodified; the record is in build/." >"$O/SOURCES.txt"
du -sh "$O"/* | sed 's/^/payload: /'
