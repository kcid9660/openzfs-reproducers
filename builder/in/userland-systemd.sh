#!/bin/bash
# userland-systemd.sh NAME OUTDIR PARENTDIR   (in the parent userland's builder, root; needs network)
# Packs a systemd userland (userlands/NAME/userland.conf, PARENT=...): the
# parent's root as built, plus SD_PKGS (systemd, udev, kmod, mount) from the
# parent's snapshot and the libraries they need, with systemd as /sbin/init.
# docs/systemd-base.md has the design.  It has no kernel modules of its own:
# the standard kernel layer boots it.  Writes to OUTDIR, as userland.sh does:
#   base.qcow2  files  userland.conf  SOURCES.txt
set -euo pipefail
NAME=${1:?name} O=${2:?outdir} PD=${3:?parentdir}
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
conf() { (set +u; . "$1"; eval "printf '%s' \"\${$2:-}\""); }
PKGS=$(conf "/src/userlands/$NAME/userland.conf" SD_PKGS | tr -s ' \t\n' ' ')
W=$(mktemp -d /tmp/sd.XXXXXX) P=$W/root
mkdir -p "$O"; rm -f "$O"/*

# ---- the parent's root, as built --------------------------------------------
qemu-img convert -q -f qcow2 -O raw "$PD/base.qcow2" "$W/parent.raw"
mkdir -p "$P"
debugfs -R "rdump / $P" "$W/parent.raw" >/dev/null 2>&1
[ -x "$P/usr/bin/busybox" ] && [ -f "$P/etc/rcS" ] || { echo "could not unpack $PD/base.qcow2" >&2; exit 1; }
rm -rf "$P/lost+found" "$W/parent.raw"

# ---- the packages (as userland-ext.sh: the snapshot service is retried) ------
C=/work/cache/apt-ext; [ -d /work ] || C=$W/apt
mkdir -p "$C/partial"; rm -f /etc/apt/apt.conf.d/docker-clean
ok=
for i in 1 2 3 4 5 6 7 8; do
	if apt-get update -qq >/dev/null 2>&1 &&
	    apt-get install -y -qq --no-install-recommends -o Dir::Cache::archives="$C" $PKGS >"$W/apt.log" 2>&1; then
		ok=1; break
	fi
	echo "apt: retry $i"; sleep $((i * 10))
done
[ -n "$ok" ] || { tail -20 "$W/apt.log" >&2; exit 1; }
skip() {
	case $1 in
	/usr/share/* | /usr/include/* | */pkgconfig/* | *.a | /etc/init.d/* | /etc/cron* | /etc/pam.d/* | \
	    /etc/kernel/* | /usr/lib/kernel/* | /usr/lib/initcpio/* | /usr/share/initramfs-tools/* | \
	    /usr/lib/udev/hwdb.d/* | /usr/lib/systemd/catalog/* | /usr/lib/systemd/user/* | \
	    /usr/lib/systemd/user-*/* | /usr/lib/systemd/boot/* | /usr/lib/systemd/repart/* | /usr/lib/systemd/network/*) return 0 ;;
	esac
	return 1
}
for p in $PKGS; do
	dpkg -L "$p" | while read -r f; do
		[ -f "$f" ] || [ -L "$f" ] || continue
		[ -d "$f" ] && [ ! -L "$f" ] && continue
		skip "$f" || echo "$f"
	done
done | sort -u >"$W/list"
tar -C / -c --no-recursion -T "$W/list" 2>/dev/null | tar -C "$P" -x --keep-directory-symlink
S=$P/usr/lib/systemd/system
# not part of what these reproducers test, or not usable here (no dbus, no
# users, no network): their units and programs
for u in systemd-networkd systemd-resolved systemd-timesyncd systemd-logind systemd-homed systemd-hostnamed \
    systemd-localed systemd-timedated systemd-userdbd systemd-firstboot systemd-pcr systemd-tpm2 systemd-boot \
    systemd-bless-boot systemd-hwdb-update systemd-journal-catalog-update systemd-journal-upload systemd-sysusers \
    systemd-update-done systemd-sysext systemd-confext systemd-network-generator systemd-pstore systemd-quotacheck \
    systemd-machine-id-commit systemd-binfmt systemd-oomd systemd-sysupdate systemd-rfkill systemd-backlight \
    getty-static getty@ serial-getty@ console-getty container-getty@ ldconfig cryptdisks hwclock x11-common procps kmod.service rc-local dbus-org fstrim dpkg-db-backup motd-news ua- apt- e2scrub; do
	rm -rf "$S/$u"* "$P/usr/lib/systemd/$u"*
	find "$S" "$P/etc/systemd/system" -name "$u*" -path '*.wants/*' -delete 2>/dev/null || true
done
rm -f "$P/usr/lib/systemd/system-generators/"{systemd-getty-generator,systemd-gpt-auto-generator,systemd-bless-boot-generator,systemd-tpm2-generator,systemd-rc-local-generator,systemd-sysv-generator,systemd-run-generator,systemd-veritysetup-generator}
# the shared libraries all of it needs that the root lacks
for pass in 1 2; do
	find "$P/usr" -type f -print | while read -r f; do
		cmp -s -n 4 "$f" <(printf '\177ELF') || continue
		LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu/systemd ldd "$f" 2>/dev/null | grep -o '/[^ ]*' || true
	done | sort -u | while read -r l; do
		case $l in "$P"/*) continue ;; esac
		r=$(readlink -f "$l"); [ -f "$r" ] || continue
		mkdir -p "$P$(dirname "$r")" "$P$(dirname "$l")"
		[ -e "$P$r" ] || { cp -L "$r" "$P$r"; echo "$r" >>"$W/libs"; }
		[ -e "$P$l" ] || [ -L "$P$l" ] || ln -s "$r" "$P$l"
	done
done
# systemd dlopens libkmod (udev's and its own module loading) and libmount's rest
for l in libkmod.so.2; do
	r=$(readlink -f "/usr/lib/x86_64-linux-gnu/$l"); cp -L "$r" "$P$r"; ln -sf "${r##*/}" "$P/usr/lib/x86_64-linux-gnu/$l"
done

# ---- the system ---------------------------------------------------------------
rm -f "$P/usr/sbin/init"; ln -s ../lib/systemd/systemd "$P/usr/sbin/init"
for t in systemctl; do for l in reboot poweroff halt shutdown; do rm -f "$P/usr/sbin/$l" "$P/usr/bin/$l"; ln -s ../bin/systemctl "$P/usr/sbin/$l"; done; done
echo 5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a >"$P/etc/machine-id"
echo zfs-repro >"$P/etc/hostname"
printf '/dev/vda / ext4 rw 0 0\ntmpfs /tmp tmpfs mode=1777 0 0\ntmpfs /var/tmp tmpfs mode=1777 0 0\n' >"$P/etc/fstab"
rm -f "$P/etc/mtab"; ln -s ../proc/self/mounts "$P/etc/mtab"
mkdir -p "$P/zfs" "$P/demo" "$P/var/log" "$P/var/lib" "$P/etc/systemd/system"
# the users and groups the rules, tmpfiles and units name
grep -q '^nobody:' "$P/etc/passwd" || echo 'nobody:x:65534:65534:nobody:/:/bin/false' >>"$P/etc/passwd"
g=100; for n in adm tty disk lp mail kmem dialout cdrom floppy tape audio video input kvm render sgx users utmp shadow staff systemd-journal nogroup; do
	grep -q "^$n:" "$P/etc/group" || { echo "$n:x:$g:" >>"$P/etc/group"; g=$((g + 1)); }
done
Z=$P/usr/lib/zfs-repro; mkdir -p "$Z"
cat >"$Z/setup" <<'EOF'
#!/bin/bash
# (bash: busybox's sh runs its own depmod, which kmod's modprobe can't read)
# zfs-repro systemd base: runs once per boot, after multi-user.target.  The
# first time it installs the image's OpenZFS build into the root disk (tools,
# libraries, modules, and the units of the build's own commit), so that every
# later boot is the boot of an installed system.  It never loads zfs.
OSNAME="Linux, systemd" SER1=/dev/ttyS1 ZSBIN=/usr/sbin ZLIB=/usr/lib
[ -f /etc/demo-base.conf ] && . /etc/demo-base.conf
disk_list() { ls /sys/block | sed -n 's|^vd|/dev/vd|p'; }
serial_of() { cat "/sys/block/${1#/dev/}/serial" 2>/dev/null; }
mount_repro() { mountpoint -q "$2" || mount -t ext4 -o ro "$1" "$2"; }
run_dev() { if [ -b "${1}1" ]; then echo "${1}1"; else echo "$1"; fi; }
K=/usr/lib/modules/$(uname -r)
load_zfs() {	# BUILDDIR: install, not load
	# demo_setup made links into /zfs, which isn't mounted early in a boot
	for f in "$1"/sbin/*; do cp -f --remove-destination "$f" "$ZSBIN/"; done
	for f in "$1"/lib/*; do rm -f "$ZLIB/${f##*/}"; cp -L "$f" "$ZLIB/"; done
	if [ ! -f /etc/zfs-repro-installed ]; then
		mkdir -p "$K/extra"; cp "$1"/modules/*.ko "$K/extra/"; touch "$K/modules.order" "$K/modules.builtin"; depmod
		u=; for d in /demo/payload/*/; do
			[ "$(cat "$d/$BUILD/kernel.txt" 2>/dev/null)" = "$(uname -r)" ] && u=$d/$BUILD/root
		done
		[ -d "$u" ] || { LOADED="no units for this kernel on /demo/payload"; return 1; }
		cp -a "$u/." / && sync
		if [ -d "$1/zed" ]; then
			mkdir -p /etc/zfs /usr/libexec/zfs
			cp -a "$1/zed/etc" /etc/zfs/zed.d; [ -d /usr/libexec/zfs/zed.d ] || cp -a "$1/zed/libexec" /usr/libexec/zfs/zed.d
		fi
		systemctl daemon-reload; udevadm control --reload
		systemctl preset $(sed -n 's/^\(enable\|disable\) //p' /usr/lib/systemd/system-preset/50-zfs.preset) 2>/dev/null
		touch /etc/zfs-repro-installed; sync
	fi
	s=$(modinfo -F srcversion zfs | tail -1)
	grep -q "srcversion $s" "$1/build.txt" || { LOADED="modprobe zfs finds srcversion $s (NOT this build's)"; return 1; }
	LOADED="zfs $(modinfo -F version zfs | tail -1) srcversion $s is installed; $([ -d /sys/module/zfs ] && echo loaded || echo 'not loaded')"
}
. /etc/demo-common.sh
demo_setup
EOF
chmod 755 "$Z/setup"
cat >"$Z/boot.sh" <<'EOF'
# zfs-repro systemd base: helpers for demos that look at a boot (sourced by
# demo.sh: . /usr/lib/zfs-repro/boot.sh)

# reboot cleanly; the demo runs again after the boot (zr phase says where)
reboot_now() { echo; echo "# systemctl reboot"; sync; systemctl reboot; sleep 300; echo "RESULT ERROR: no reboot"; exit 2; }

# boot_report UNIT...: what this boot did.  Before any zpool or zfs command:
# those load the module themselves.
boot_report() {
	echo "# systemctl is-system-running: $(systemctl is-system-running --wait 2>&1)"
	local mod u; mod=$([ -d /sys/module/zfs ] && echo loaded || echo 'not loaded')
	echo "# the ZFS lines of this boot's journal (seconds since the kernel started):"
	journalctl -b -o short-monotonic --no-hostname |
	    grep -E "systemd-udev-trigger.service|ZFS: Loaded module|zfs-import|zfs-mount|zfs-zed.service|cannot |\.mount|Timed out|zfs-mount-generator" |
	    grep -vE 'unset environment|dev-hugepages|dev-mqueue|sys-|proc-|tmp\.mount|run-|Created slice' | cut -c1-185 | sed 's/^/    /'
	for u; do echo "    $u: $(systemctl show -p ConditionResult -p ActiveState -p Result "$u" | tr '\n' ' ')"; done
	echo "# systemctl --failed: $(systemctl --failed --no-legend --plain | awk '{ print $1 }' | tr '\n' ' ')"
	echo "# the zfs module: $mod"
	echo "# zpool status -v"; zpool status -v 2>&1 | sed 's/^/    /'
}

# list_cache POOL...: /etc/zfs/zfs-list.cache/POOL, written by this build's ZED
# and zedlet as on an installed system
list_cache() {
	local p i
	mkdir -p /etc/zfs/zfs-list.cache; systemctl start zfs-zed.service; sleep 1
	for p; do
		: >"/etc/zfs/zfs-list.cache/$p"
		zfs set relatime=off "$p"; zfs set relatime=on "$p"
		for ((i = 0; i < 100; i++)); do [ -s "/etc/zfs/zfs-list.cache/$p" ] && break; sleep 0.2; done
		sleep 1; echo "# /etc/zfs/zfs-list.cache/$p:"; cut -f1-3 "/etc/zfs/zfs-list.cache/$p" | sed 's/^/    /'
		[ -s "/etc/zfs/zfs-list.cache/$p" ] || { echo "RESULT ERROR: the zedlet wrote no list for $p"; exit 2; }
	done
}
EOF
cat >"$S/zfs-repro.target" <<'EOF'
[Unit]
Description=zfs-repro: the boot under test, then the console
Requires=multi-user.target
Wants=zfs-repro-journal.service zfs-repro-setup.service zfs-repro-console.service
After=multi-user.target
AllowIsolate=yes
EOF
cat >"$S/zfs-repro-setup.service" <<'EOF'
[Unit]
Description=zfs-repro: install the build (first boot), find the disks
After=multi-user.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/lib/zfs-repro/setup
EOF
cat >"$S/zfs-repro-journal.service" <<'EOF'
[Unit]
Description=zfs-repro: this boot's journal on the second serial port
After=multi-user.target
[Service]
ExecStart=/bin/sh -c 'stty -F /dev/ttyS1 115200 onlcr; exec journalctl -b -f -n all -o short-monotonic --no-hostname >/dev/ttyS1'
EOF
cat >"$S/zfs-repro-console.service" <<'EOF'
[Unit]
Description=zfs-repro: root shell on the console
After=zfs-repro-setup.service
[Service]
Environment=TERM=vt102
ExecStart=/etc/shell
Restart=always
RestartSec=0
StandardInput=tty
StandardOutput=tty
StandardError=tty
TTYPath=/dev/ttyS0
TTYReset=yes
SendSIGHUP=yes
EOF
ln -sf zfs-repro.target "$S/default.target"
# a clean reboot: the VM runs with -no-reboot, so the last thing the shutdown
# does is to ask the host (as `zr trigger powercut` does) to start it again
mkdir -p "$P/usr/lib/systemd/system-shutdown"
cat >"$P/usr/lib/systemd/system-shutdown/zfs-repro" <<'EOF'
#!/bin/sh
[ "$1" = reboot ] || exit 0
stty -F /dev/ttyS2 raw -echo 115200 2>/dev/null
# (a newline first: the host's last answer may have been echoed without one)
for i in 1 2 3; do printf '\nZR reboot trigger powercut\n' >/dev/ttyS2; sleep 20; done
EOF
chmod 755 "$P/usr/lib/systemd/system-shutdown/zfs-repro"
# the prompt's poweroff (.bash_profile) exports the pools first; here a pool
# must stay as the demo left it
sed -i '/^# export the pools first/d; /^poweroff() {/d' "$P/root/.bash_profile"
find "$P/usr/lib/systemd" "$P/usr/lib/udev" "$P/usr/lib/x86_64-linux-gnu" "$P/usr/bin" "$P/usr/sbin" -type f ! -name busybox -exec strip --strip-unneeded {} + 2>/dev/null || true

# ---- image (as builder/in/userland.sh; more inodes, room for the build) -------
export E2FSPROGS_FAKE_TIME=${SOURCE_DATE_EPOCH:-0}
find "$P" -exec touch -h -d "@${SOURCE_DATE_EPOCH:-0}" {} +
kb=$(du -sk --apparent-size "$P" | cut -f1)
echo "systemd userland tree: ${kb} KiB, $(find "$P" | wc -l) files"
truncate -s $(( (kb * 15 / 10 + 262144) * 1024 )) "$W/base.ext4"
mkfs.ext4 -q -F -L zfsdemo -m 0 -N 16384 -O ^has_journal -U clear -E root_owner=0:0,hash_seed=00000000-0000-0000-0000-000000000000 -d "$P" "$W/base.ext4"
qemu-img convert -q -c -o compression_type=zlib -f raw -O qcow2 "$W/base.ext4" "$O/base.qcow2"
(cd "$P" && find . | sed 's/^\.//' | sort) >"$O/files"
q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
{
	echo "NAME=$(q "$NAME")"
	for k in NAME:PARENT DISTRO:DISTRO ZLIB:ZLIB SNAPSHOT:SNAPSHOT; do echo "${k#*:}=$(q "$(conf "$PD/userland.conf" "${k%:*}")")"; done
	echo "SYSTEMD=$(q "$(dpkg-query -W -f='${Version}' systemd)")"
} >"$O/userland.conf"
{
	echo "SOURCES for the zfs-repro systemd userland $NAME (the kernel: the target's SOURCES.txt)"
	echo
	echo "It is the userland $(conf "$PD/userland.conf" NAME) (its SOURCES.txt follows), plus files of these packages:"
	{ echo $PKGS | tr ' ' '\n'; while read -r l; do { dpkg-query -S "$l" 2>/dev/null || dpkg-query -S "${l#/usr}" 2>/dev/null || true; } | head -1 | cut -d: -f1; done <"$W/libs"; } | sort -u | while read -r p; do
		IFS=$'\t' read -r pv sp sv <<<"$(dpkg-query -W -f='${Version}\t${source:Package}\t${source:Version}\n' "$p" | head -1)"
		echo "  $p $pv"
		echo "      source: https://launchpad.net/ubuntu/+source/$sp/$sv"
	done
	echo "and files written by builder/in/userland-systemd.sh (no package): /usr/lib/zfs-repro/, zfs-repro*.service,"
	echo "zfs-repro.target, the system-shutdown hook, /etc/fstab, /etc/machine-id, /etc/hostname."
	echo
	echo "================================================================================"
	cat "$PD/SOURCES.txt"
} >"$O/SOURCES.txt"
rm -rf "$W"
ls -l "$O"
