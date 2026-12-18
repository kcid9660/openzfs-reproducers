# Targets

A target is one kernel that openzfs/zfs CI's `zfs-qemu` workflow tests on.
`bases/TARGET/base.conf` names it after the CI platform and pins it. Every
reproducer is built for every x86_64 Linux target unless its
`reproducer.conf` says otherwise (`TARGETS`, `SKIP_TARGETS`), and FreeBSD
targets are added per reproducer (`LOCAL_TARGETS`).

## Where the kernel versions come from

openzfs/zfs CI boots each platform's cloud image
(`.github/workflows/scripts/qemu-2-start.sh` on upstream master) and then
updates it (`qemu-3-deps-vm.sh`: `dnf update`, `apt-get upgrade`, Alpine's
`linux-stable` instead of `linux-virt`), so the kernel is the distribution's
newest at the time of the run. The versions here are the `uname -r` of the
test VMs (`vm1`, `vm2`) in upstream run 38670952121 (2026-10-15, all 15
platforms):

| target | CI name | kernel (`uname -r`) | package source | builder image |
|---|---|---|---|---|
| ubuntu22 | ubuntu22 | 5.15.0-198-generic | snapshot.ubuntu.com 20261015T000000Z: `linux-image-`, `linux-modules-`, `linux-headers-` | ubuntu:22.04 (digest) |
| ubuntu24 | ubuntu24 | 6.8.0-142-generic | the same | ubuntu:24.04 (digest) |
| ubuntu26 | ubuntu26 | 7.0.0-34-generic | the same | ubuntu:26.04 (digest) |
| debian12 | debian12 | 6.1.0-53-amd64 | deb.debian.org / security.debian.org: `linux-image-` (signed), `linux-headers-` | debian:12 (digest) |
| debian13 | debian13 | 6.12.111+deb13-amd64 | the same | debian:13 (digest) |
| almalinux8 | almalinux8 | 4.18.0-553.173.1.el8_10.x86_64 | repo.almalinux.org BaseOS: `kernel-core`, `kernel-devel` (by URL) | almalinux:8 (digest) |
| almalinux9 | almalinux9 | 5.14.0-687.56.1.el9_8.x86_64 | BaseOS/AppStream: `kernel-core`, `kernel-modules-core`, `kernel-devel` | almalinux:9 (digest) |
| almalinux10 | almalinux10 | 6.12.0-211.65.1.el10_2.x86_64 | the same | almalinux:10 (digest) |
| fedora43 | fedora43 | 7.2.10-100.fc43.x86_64 | kojipkgs.fedoraproject.org: `kernel-core`, `kernel-modules-core`, `kernel-devel` | fedora:43 (digest) |
| fedora44 | fedora44 | 7.2.10-200.fc44.x86_64 | the same | fedora:44 (digest) |
| alpine3-24 | alpine3-24 | 7.1.5-0-stable | dl-cdn.alpinelinux.org v3.24: `linux-stable=7.1.5-r0`, `linux-stable-dev` | alpine:3.24 (digest) |
| freebsd14-4r | freebsd14-4r | 14.4-RELEASE (releng/14.4-n273675-a456f852d145) | FreeBSD CI image (download.freebsd.org CI-IMAGES) | built on FreeBSD |
| freebsd15-1r | freebsd15-1r | 15.1-RELEASE (releng/15.1-n283562-96841ea08dcf) | the same | built on FreeBSD |
| freebsd15-1s | freebsd15-1s | 15.1-STABLE (stable/15-n285872-a689dd9f2b17, 2026-10-08 snapshot) | FreeBSD CI snapshot | built on FreeBSD |
| freebsd16-0c | freebsd16-0c | 16.0-CURRENT (main-n289844-a52c50b4b7c2, 2026-10-05 snapshot) | the same | built on FreeBSD |

Not in the matrix: upstream's optional platforms (`centos-stream9/10`,
`debian11`, `freebsd14-5s`, `archlinux`, `tumbleweed`), which the default
`zfs-qemu` run doesn't use.

## How a target is built

- `builder/Containerfile.FAMILY` (ubuntu, debian, rhel, fedora = rhel, alpine)
  makes the target's builder from the distribution's container image (pinned
  by digest): the compiler and build tools, the kernel headers, and the
  kernel package unpacked. `builder/in/kernel-stage.sh` keeps only the
  vmlinuz and the modules the VM needs (virtio_pci, virtio_blk, ext4,
  virtio_net, virtio_rng, loop, the zlib and crc32c modules, and their
  dependencies), uncompressed, so the builder image stays small.
- `builder/in/kernel.sh` packs the target: the vmlinuz, and an initramfs
  (the userland's static busybox and those modules) when the boot path
  (virtio_pci, virtio_blk, ext4) isn't built in. Ubuntu's generic kernels have
  it built in and get no initramfs; the others do (about 1.5 MB, xz).
- Each OpenZFS commit's modules are built in the target's builder
  (`builder/in/zfs.sh kmod`, `--with-config=kernel` against the target's
  headers, with the distribution's compiler); the tools are built once per
  commit in the userland builder (`zfs.sh user`). A build fails if `zfs.ko`
  needs a kernel module the target doesn't load.
- The packages that aren't on a dated snapshot service (Debian, AlmaLinux,
  Alpine) are pinned by exact version; the distribution's toolchain is what
  its repositories have when the builder is made. Fedora's kernels come from
  koji, which keeps every build, so they stay fetchable. Debian keeps a kernel
  ABI (`6.1.0-53`) until the next one, AlmaLinux keeps the kernels of the
  current minor release, and Alpine keeps only the latest `linux-stable`: when
  one of them goes, CI's builder for that target fails until the target is
  moved on (the cached builder keeps working meanwhile).

- The extended kernel layer (`BASE='ext'`, docs/reproducer-format.md) is
  built from the same pins: `builder/in/kernel-ext-modules.sh` fetches, in
  the target's builder, the packages that hold the rest of the module tree
  (Ubuntu `linux-modules-K` and `linux-modules-extra-K`; Debian
  `linux-image-K`; AlmaLinux and Fedora `kernel-modules-core`,
  `kernel-modules`, `kernel-modules-extra`, next to `KERNEL_RPMS`'
  kernel-core; Alpine `linux-stable=APKVER`), and
  `builder/in/kernel-ext.sh` writes it, with its `modules.dep`, into an
  overlay of the extended userland. Its cache key covers the standard
  kernel's and the extended userland's, so moving a target rebuilds it too.

## Moving a target to a newer kernel

1. Read the kernel from a recent upstream run: `gh run view -R openzfs/zfs
   --job JOB --log | grep -aE '^.*Linux vm1 '` (or FreeBSD's `FreeBSD vm1`).
2. Change `KERNEL` (and `KERNEL_RPMS`, `APKVER` or `SNAPSHOT`) in
   `bases/TARGET/base.conf`, and `IMAGE` if the distribution's image moved.
3. CI rebuilds that target's builder, kernel and modules (their cache keys
   include base.conf) and checks every reproducer on it. The new images get
   new tags (the kernel is in the tag); the old ones stay.

## Opt-in targets

A target whose base.conf sets `OPTIN='DATE: why'` is left out of the default
target set, but is current: a reproducer builds on it
only when its `reproducer.conf` names it in `TARGETS`. Use it for a kernel
that matters to one bug, such as `ubuntu24k155` (Ubuntu 24.04's 6.8.0-155,
the first kernel line with `super_set_uuid()` but no VFS `FS_IOC_GETFSUUID`
handler), so the other reproducers aren't built on it too.

- `debian13kasan`: Debian 13's 6.12.121 (`6.12.121+deb13-amd64`, the kernel
  of openzfs/zfs#20239's reporter) rebuilt with KASAN (generic, inline),
  `DEBUG_LIST`, `DEBUG_OBJECTS`, `SLUB_DEBUG`, `DEBUG_VM` and KFENCE;
  `uname -r` is `6.12.121+deb13-kasan`. `builder/Containerfile.debiankasan`
  (FAMILY=debiankasan) fetches Debian's `linux-source-6.12` and the
  `linux-headers` package (for its `.config`) from snapshot.debian.org,
  pinned by SHA1 and SHA256 in `KERNEL_SRC`, cuts the modules down with
  `localmodconfig` to `builder/in/debian13kasan.lsmod`, merges
  `builder/in/debian13kasan.config`, turns debug info off, and builds bzImage
  and the modules with Debian 13's gcc. It keeps a trimmed build tree in
  `/usr/src/linux-KERNEL` (as `kernelorg` does), and kbuild builds the
  OpenZFS modules against it with the kernel's KASAN instrumentation. The
  boot path stays modular, as in Debian's kernel, so it has an initramfs.
  The two `builder/in` files are in its builder's and kernel layer's cache
  keys (`famfiles` in builder/build.sh). The fragment is the same as
  zfs-bug-hunt's `repros/i20239/kasan.config`. For soak reproducers that
  watch the kernel log for KASAN reports; expect the guest to run 2-3 times
  slower than on `debian13`.

## arm64 with 64K pages (opt-in)

`ubuntu26-arm64k` (Ubuntu 26.04's `7.0.0-34-generic-64k`) and
`ubuntu24-arm64k` (Ubuntu 24.04's `6.8.0-142-generic-64k`) are the
distributions' arm64 kernels with 64 KiB pages, the same ABIs as `ubuntu26`
and `ubuntu24`. A page larger than a ZFS block takes other paths
(`zfs_putpage()`, `zfs_fillpage()`, `update_pages()`, `mappedread()`, the
ZIL's write-state choice for a syncing putpage); openzfs/zfs#20227's aarch64
report is on such a kernel. openzfs/zfs CI has no arm64 job. Both are opt-in
(`TARGETS='... ubuntu26-arm64k'`), and run only under emulation on an x86_64
host:

- The builders (`userlands/ubuntu24-arm64`, the targets' module builds) are
  arm64 containers under qemu-user (binfmt_misc on the build host). OpenZFS
  is built natively there, not cross-compiled; a failed build is retried
  once. `builder/in/userland-arch.sh` runs `userland.sh` for the arm64
  userland, and `builder/in/kernel-arch.sh` turns Ubuntu's arm64 vmlinuz
  (26.04: a PE wrapper around an EFI zboot image, zstd inside) into the
  gzipped raw Image that qemu's `-kernel` boots. Both are only in the arm64
  userland's and targets' cache keys.
- The VMs run in `qemu-system-aarch64` (`virt`, TCG, `-cpu max`) from the
  `:runtime-aarch64` layer (`runtime/Containerfile.aarch64`), under the
  arm64 userland's images only. `runtime/zfs-repro-qemu-aarch64` maps the
  launcher's x86_64 command line: the three serial ports become PCI 16550s,
  which Linux names `ttyS0`-`ttyS2` as on x86_64, and in that layer only
  `runtime/zfs-repro-vm-aarch64.sed` makes the launcher use TCG with
  timeouts 20 times the reproducer's (`ZFS_REPRO_TMULT`); no
  `--device /dev/kvm`. The x86_64 runtime, userland and targets are
  unchanged (same files, same cache keys and tags).
- A demo that assumes 4 KiB pages misbehaves here: `fix-mmap-eof-extend`'s
  `copy` mode (`copy_file_range()` at 4 KiB offsets) reads nothing on 64K
  pages, so its check ends `RESULT ERROR` although the other modes show the
  bug and the fix.
- Not available: disk hotplug (`zr trigger unplug`/`plug`; the `virt`
  machine's root PCIe bus can't hotplug) and `BASE='ext'`.
- Their snapshot is 20261216, not 20261015: the Containerfile installs
  ca-certificates from the image's live archive first, which now brings a
  libssl3t64 newer than 20261015's libssl-dev accepts.
- Not in CI yet: the workflow sets up no qemu-user, and no reproducer
  names these targets on main. Build locally with
  `builder/build.sh all ID ubuntu26-arm64k` (explicit targets need no
  `TARGETS` change).
- Timings on claude-box (12 cores, shared and heavily loaded, load 20-70)
  on 2026-12-16: an arm64 builder image 4-14 minutes; one OpenZFS build
  under qemu-user 45-110 minutes for the tools and 65-130 for the modules
  (a full repro + fixed pair from nothing is several hours); a VM boots to
  the demo in about 30 s. `--check` on `ubuntu26-arm64k`:
  `fix-dyn-gang-header-import` repro `RESULT BUG` (352 s) and fixed
  `RESULT OK` (472 s), both `--disk` inspections as expected (30 s each);
  `fix-20227-mmap-fdatasync-deadlock-v7` repro `RESULT BUG` (fdatasync deadlock, 129 s) and fixed
  `RESULT OK` (145 s). On `ubuntu24-arm64k` the same reproducer's repro
  deadlocks in its sync_file_range run (`RESULT BUG`, 149 s; on 6.8
  fdatasync doesn't) and fixed is `RESULT OK` (123 s). In the guest `uname -r` is `7.0.0-34-generic-64k`
  and `/proc/self/smaps` shows `KernelPageSize: 64 kB` (the minimal
  userland has no getconf).

## Adding a target

Add `bases/NAME/base.conf` with `OS`, `ARCH`, `DISTRO`, `USERLAND`, `FAMILY`,
`IMAGE`, `KERNEL` and the family's pins. A new distribution family needs a
`builder/Containerfile.FAMILY` that installs a compiler, autotools, the
kernel headers and the kernel package, and ends with `kernel-stage.sh KERNEL
ROOT KSRC KOBJ`. Another architecture needs a userland for it
(`userlands/NAME/userland.conf` with `ARCH`) and, in the base.conf, `QEMU`
and `MACHINE` for the runtime (see the arm64 targets above).
