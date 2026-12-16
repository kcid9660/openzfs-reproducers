# sed -f script for zfs-repro-vm in the :runtime-aarch64 layer
# (Containerfile.aarch64): an arm64 base (QEMU=zfs-repro-qemu-aarch64)
# always runs under TCG, with the timeouts 20x the reproducer's
# (ZFS_REPRO_TMULT overrides), and without the advice to pass /dev/kvm.
/^detect_accel() {$/a\
	if [ "$(bv QEMU)" = zfs-repro-qemu-aarch64 ]; then\
		ACCEL=tcg CPU=max TMULT=${ZFS_REPRO_TMULT:-20}\
		warn "this is an arm64 VM: KVM can't run it on this host, so it runs under"\
		warn "software emulation (TCG) only, many times slower than KVM; the timeouts"\
		warn "are ${TMULT}x the reproducer's.  /dev/kvm is not needed (or used)."\
		return\
	fi
