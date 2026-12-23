# Design: the systemd base (BASE='systemd')

Some bugs are in the boot: which systemd unit runs when, what udev has done by
then, what a generator wrote. The standard guest can't show them. Its PID 1 is
busybox init, `/etc/rcS` loads the image's `zfs.ko` before the prompt, and the
extended base leaves systemd's units out.

## What it is

- A userland variant, `userlands/ubuntu24-systemd`, like `uutils`: the ubuntu24
  root plus systemd, udev, kmod and util-linux's mount from the same Ubuntu
  snapshot. The existing variant code in `builder/build.sh` builds and tags it.
  No shared script, runtime or cache key changes, so no other image is rebuilt.
- It boots with the target's standard kernel layer. That needs the boot path
  and the modules zfs.ko depends on to be built in, which is true for the
  Ubuntu targets. Other targets aren't supported yet.
- PID 1 is systemd. `zfs.ko` is in the module tree (`modprobe zfs` finds it)
  but nothing of ours loads it: whether it gets loaded is what the demo is about.

## How a reproducer opts in

- `BASE='systemd'` in `reproducer.conf`.
- `payload.sh` calls `builder/in/systemd-units.sh`. It renders the units,
  preset, udev rules, zfs-mount-generator and zedlets of each build's own
  commit, so repro and fixed each boot their own units. It builds the whole
  userland once more per commit, and keeps the result in `work/cache/units`.

## One boot

1. On the first boot `zfs-repro-setup` (ordered after multi-user.target) copies
   the build's tools, libraries, modules and units into the root disk, runs
   depmod and applies the preset. From then on the root is an installed system,
   and nothing it boots from is on /demo or /zfs.
2. The demo creates its pool and runs `systemctl reboot`.
3. A shutdown hook, run after everything is unmounted, asks the host for the
   existing `powercut` trigger (the VM runs with -no-reboot, and the disks are
   already unmounted by then). The host starts the VM again on the same root
   overlay and run disks and types the demo at the next prompt. `zr phase`
   says where to go on. So `reboot` typed by hand works too.
4. Our setup and console units run after multi-user.target, so they can't
   change the order of what is tested.

## What the demo sees

- `journalctl -b -o short-monotonic` for the order and times, `systemctl show`
  for conditions and results, `systemctl --failed`, `zpool status`.
- systemd's own `[  OK  ]` lines are on the console. The whole journal goes to
  the second serial port, next to the bash trace.
- Each demo repeats the boot, prints one block per boot and ends with one
  RESULT line.

## Size and boot time

Measured 2026-12-24 on ubuntu24:

| | standard | systemd |
|---|---|---|
| userland disk (compressed qcow2) | 10.0 MB | 19.1 MB |
| one image, unpacked | ~103 MB | 112 MB |
| one image, to download (gzip) | ~54 MB (layers.md) | 61 MB |

- Start of the VM to the first prompt, with the install: 3 to 8 s with KVM.
- systemd's "Startup finished": 3.5 to 9 s, on a busy host.
- A demo with three boots takes 30 to 60 s. The late-disk one, which waits for
  its disk, takes about 100 s.

## Limits

- No initramfs: the dracut and root-on-ZFS cases need another base.
- No dbus, logind or network.
- The packages' maintainer scripts don't run. The units are upstream's, not
  Ubuntu's patched ones, which is what these bugs are about.
