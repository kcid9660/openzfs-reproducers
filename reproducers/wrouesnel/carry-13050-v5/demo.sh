#!/bin/bash
# demo.sh -- wrouesnel/carry-13050-v5 (openzfs/zfs#13050, @ColMelvin).
# pam_zfs_key only tries to unlock and mount a user's encrypted home in the
# session that takes the user's session counter from 0 to 1.  If that first
# session has no password (an ssh key login, su/sudo from another user), the
# home stays locked, and a later session that does give the right password
# returns early because the counter is now 2: the home stays locked until
# every session of that user has closed.
#
# An Ubuntu 24.04 root (payload, made with the image) gets this build's
# userland and pam_zfs_key.so, with Linux-PAM and pamtester; pamtester runs
# in a chroot of it, with the PAM service the ZTS pam tests use
# (password/auth/session optional pam_zfs_key homes=c13050/home).
#   Case 1: session 1 with no password, then session 2 with the right one
#     master: counter=2, keystatus=unavailable, home not mounted
#     fix:    counter=2, keystatus=available, home mounted
#   Case 2: the home already mounted by the administrator, a session with no
#     password (review of the PR: don't prompt when nothing needs unlocking)
#     master: "Password:" prompt;   fix: no prompt
#   Case 3: the home mounted, `authenticate` with pam_zfs_key REQUIRED and a
#     wrong password: rejected on both (the password check is master's)
#   Case 4: the home locked, a session with a wrong password: fails and the
#     home stays locked on both
set -u
. /etc/demo-env 2>/dev/null
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/demo/bin LANG=C
P=c13050 U=c13050user W=/w
x() { echo "# $*"; "$@"; }
die() { echo "RESULT ERROR: $*"; exit 2; }
step() { echo; echo "=== $*"; }
PL=$(ls -d /demo/payload/*/ 2>/dev/null | head -1); PL=${PL%/}
[ -d "$PL/common/root" ] && [ -d "$PL/$DEMO_BUILD/root" ] || die "no payload in /demo/payload"

step "pam_zfs_key ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build))"
sed 's/^/   /' "$PL/$DEMO_BUILD/build/summary.txt"

mkdir -p $W
mount -t tmpfs -o size=1024m demo-w $W || die "cannot mount a tmpfs on $W"
R=$W/root; mkdir -p $R
cp -a "$PL/common/root/." $R/ && cp -a "$PL/$DEMO_BUILD/root/." $R/ || die "cannot lay out the root"
chroot $R ldconfig
MOD=$(cd $R && find usr/lib -name pam_zfs_key.so | head -1)
[ -n "$MOD" ] || die "no pam_zfs_key.so in the payload"
MOD=/$MOD
mkdir -p $R/dev $R/proc $R/run; mount --bind /dev $R/dev; mount -t proc proc $R/proc
# the user, in the chroot's own files
echo "$U:x:1000:1000:demo user:/home/$U:/bin/bash" >>$R/etc/passwd
echo "$U:x:1000:" >>$R/etc/group
in_root() { chroot $R "$@"; }
RUN=/run/$P

step "a pool with an encrypted home for $U (passphrase testpass), locked and unmounted"
truncate -s 256M $W/disk
x zpool create -f -o cachefile=none $P $W/disk || die "zpool create failed"
x zfs create -o mountpoint=/home $P/home
echo "# echo testpass | zfs create -o encryption=aes-256-gcm -o keyformat=passphrase -o keylocation=prompt $P/home/$U"
echo testpass | zfs create -o encryption=aes-256-gcm -o keyformat=passphrase -o keylocation=prompt $P/home/$U ||
    die "zfs create of the home failed"
x zfs unmount $P/home/$U; x zfs unload-key $P/home/$U
SVC=pam_zfs_key_demo
printf '%s\trequired\tpam_permit.so\n%s\toptional\t%s\t%s\n' \
    password password "$MOD" "homes=$P/home runstatedir=$RUN" \
    auth     auth     "$MOD" "homes=$P/home runstatedir=$RUN" \
    session  session  "$MOD" "homes=$P/home runstatedir=$RUN" >$R/etc/pam.d/$SVC
echo "# cat /etc/pam.d/$SVC"; sed 's/^/   /' $R/etc/pam.d/$SVC
state() { echo "   -> counter=$(cat $R$RUN/1000 2>/dev/null || echo none) keystatus=$(zfs get -H -o value keystatus $P/home/$U) mounted=$(zfs get -H -o value mounted $P/home/$U)"; }
pt() {	# INPUT ARGS...: pamtester in the chroot; its output (prompts included) indented
	local in=$1; shift
	echo "# $( [ "$in" = none ] && echo 'pamtester ... </dev/null' || echo "echo $in | pamtester ...") $*"
	if [ "$in" = none ]; then in_root pamtester "$@" </dev/null >$W/pt.out 2>&1
	else echo "$in" | in_root pamtester "$@" >$W/pt.out 2>&1; fi
	sed 's/^/   /' $W/pt.out; echo
}
# the administrator unlocks and mounts the home where the chroot sees it
# (a chroot's /proc/self/mounts doesn't list mounts outside its root)
admin_mount() {
	echo "# echo testpass | zfs load-key $P/home/$U"; echo testpass | zfs load-key $P/home/$U
	echo "# mount -t zfs -o zfsutil $P/home/$U /home/$U    (in the chroot's /home)"
	mkdir -p $R/home/$U; mount -t zfs -o zfsutil $P/home/$U $R/home/$U
}
reset_home() {
	zfs get -H -o value mounted $P/home/$U | grep -q yes && zfs unmount $P/home/$U
	zfs get -H -o value keystatus $P/home/$U | grep -q available && zfs unload-key $P/home/$U
	rm -f $R$RUN/1000
}

step "case 1: session 1 has no password (an ssh key login), session 2 gives the right one"
pt none $SVC $U open_session; state
pt testpass $SVC $U open_session; state
m1=$(zfs get -H -o value mounted $P/home/$U) k1=$(zfs get -H -o value keystatus $P/home/$U)
echo "# zpool status -v $P"; zpool status -v $P
pt none $SVC $U close_session; state
pt none $SVC $U close_session; state
reset_home

step "case 2: the home unlocked and mounted by the administrator, then a session with no password"
admin_mount; state
pt none $SVC $U open_session; state
prompt2=no; grep -q 'Password' $W/pt.out && prompt2=yes
echo "case 2: password prompt=$prompt2"
pt none $SVC $U close_session; state
reset_home

step "case 3: the home mounted, authenticate with pam_zfs_key required and a wrong password"
admin_mount; state
printf 'auth\trequired\t%s\t%s\n' "$MOD" "homes=$P/home runstatedir=$RUN" >$R/etc/pam.d/${SVC}_auth
echo wrongpass | in_root pamtester ${SVC}_auth $U authenticate >$W/pt.out 2>&1; rc3=$?
echo "# echo wrongpass | pamtester ${SVC}_auth $U authenticate"; sed 's/^/   /' $W/pt.out; echo "   exit=$rc3"
reset_home

step "case 4: the home locked, a session with a wrong password"
state
pt wrongpass $SVC $U open_session; state
m4=$(zfs get -H -o value mounted $P/home/$U) k4=$(zfs get -H -o value keystatus $P/home/$U)
pt none $SVC $U close_session; state
reset_home

step "end state"
echo "# zpool status -v $P"; zpool status -v $P
x zpool export $P
umount $R/proc; umount $R/dev
echo
echo "case 1: after session 2 with the right password: keystatus=$k1 mounted=$m1; case 2: prompt=$prompt2; case 3: wrong password exit=$rc3; case 4: wrong password session keystatus=$k4 mounted=$m4"
if [ $rc3 = 0 ]; then
	echo "RESULT ERROR: a wrong password authenticated a user whose home is mounted"; exit 2
elif [ "$m4" != no ] || [ "$k4" != unavailable ]; then
	echo "RESULT ERROR: a session with a wrong password unlocked the home"; exit 2
elif [ "$m1" = no ] && [ "$k1" = unavailable ]; then
	echo "RESULT BUG: the first session had no password, so the second session's right password was never tried (counter 2): the home stays locked until every session closes"; exit 1
elif [ "$m1" = yes ] && [ $prompt2 = no ]; then
	echo "RESULT OK: the second session's password unlocked and mounted the home; a session for an already mounted home asks for no password; a wrong password still fails to authenticate and unlocks nothing"
else
	echo "RESULT ERROR: unexpected state (case 1 mounted=$m1 keystatus=$k1, case 2 prompt=$prompt2)"; exit 2
fi
