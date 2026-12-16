#!/bin/bash
# kernel-arch.sh OUTDIR   (in the target's builder, after kernel.sh; targets
# of another architecture only, builder/build.sh cmd_kernel)
# qemu boots OUTDIR/vmlinuz directly (-kernel, no firmware).  Ubuntu's arm64
# vmlinuz is an EFI application: a PE wrapper (.linux, .dtbauto, ... sections)
# around an EFI zboot image whose payload is the zstd-compressed kernel, and
# qemu's arm64 loader takes neither.  This replaces vmlinuz with the raw arm64
# Image inside it, gzip-compressed (qemu decompresses a gzipped Image).  A
# vmlinuz that is already a raw Image (or a gzipped one) is left alone.
set -euo pipefail
O=${1:?outdir}
python3 - "$O/vmlinuz" <<'PY'
import gzip, struct, subprocess, sys
p = sys.argv[1]
d = open(p, 'rb').read()
def is_image(b): return len(b) > 0x40 and b[0x38:0x3c] == b'ARMd'
if is_image(d) or d[:2] == b'\x1f\x8b':
    print("kernel-arch: vmlinuz is already an Image"); sys.exit(0)
steps = []
# a PE wrapper with a .linux section (systemd-stub / UKI layout): its contents
if d[:2] == b'MZ' and d[4:8] != b'zimg':
    pe = struct.unpack('<I', d[0x3c:0x40])[0]
    assert d[pe:pe + 4] == b'PE\0\0', "not a PE file"
    nsec = struct.unpack('<H', d[pe + 6:pe + 8])[0]
    s = pe + 24 + struct.unpack('<H', d[pe + 20:pe + 22])[0]
    for i in range(nsec):
        name, vsz, va, rsz, roff = struct.unpack('<8sIIII', d[s + 40 * i:s + 40 * i + 24])
        if name.rstrip(b'\0') == b'.linux':
            d = d[roff:roff + min(vsz, rsz)]; steps.append('PE .linux'); break
    else:
        sys.exit("kernel-arch: a PE vmlinuz without a .linux section")
# an EFI zboot image: "zimg", payload offset and size, compression type
if d[:2] == b'MZ' and d[4:8] == b'zimg':
    off, size = struct.unpack('<II', d[8:16])
    comp = d[0x18:0x38].split(b'\0')[0].decode()
    cmd = {'gzip': ['gzip', '-dc'], 'zstd': ['zstd', '-qdc'], 'xz': ['xz', '-dc'],
           'lzma': ['xz', '--format=lzma', '-dc']}.get(comp)
    if not cmd: sys.exit("kernel-arch: zboot payload compressed with %s: not handled" % comp)
    d = subprocess.run(cmd, input=d[off:off + size], stdout=subprocess.PIPE, check=True).stdout
    steps.append('zboot ' + comp)
if not is_image(d): sys.exit("kernel-arch: no arm64 Image found in vmlinuz")
with open(p, 'wb') as f:
    f.write(gzip.compress(d, compresslevel=9, mtime=0))
print("kernel-arch: vmlinuz = the raw Image (%s), %d bytes, gzipped" % (' -> '.join(steps), len(d)))
PY
