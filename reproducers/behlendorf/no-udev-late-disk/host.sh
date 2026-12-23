# host.sh: the disk of the second pool is late.  After the first reboot every
# boot starts without run disk 1; it is plugged in LATE seconds later, as a
# slow enclosure or controller would show it.
LATE=20
rm -f "$D/late"	# (sourced again for each run of --runs)
declare -F stock_qemu_args >/dev/null || eval "stock_$(declare -f qemu_args)"
qemu_args() {	# as the launcher's, without run disk 1's device while $D/late exists
	local i a=() skip=
	stock_qemu_args "$@"
	[ -f "$D/late" ] || return 0
	for ((i = 0; i < ${#A[@]}; i++)); do
		if [ "${A[i]}" = -device ] && [[ ${A[i + 1]} == *,id=rd1,* ]]; then i=$((i + 1)); continue; fi
		a+=("${A[i]}")
	done
	A=("${a[@]}")
}
trigger_powercut() {	# (also what `systemctl reboot` in the guest ends in)
	touch "$D/late"
	(sleep $LATE; hlog "vm$1: plugging run disk 1, $LATE s after the start"; disk_plug "$1" 1) &
	vm_reboot "$1"
}
