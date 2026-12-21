#!/usr/bin/env ksh
# sigpipe_subshell: a ZTS-style test with the pattern of
# block_cloning_resilver_free's `kstat dbgmsg | grep -q PATTERN`. A function
# writes with awk into a pipeline whose reader (grep -q) exits at its first
# match, and calls log_fail when awk fails, as kstat.shlib's _kstat_linux
# does. With SIGPIPE at its default, awk and then the function's subshell
# die of SIGPIPE when they write to the closed pipe. With SIGPIPE ignored,
# the writes fail with EPIPE instead, and log_fail goes on to run the test's
# log_onexit cleanup in the pipeline's subshell, in the middle of the test
# (block_cloning_resilver_free's cleanup destroys its pool there).
. $ZTS_LIB/logapi.shlib
MAIN=${.sh.pid}
LOG=/tmp/zts-sigpipe-cleanups
: >$LOG
function cleanup
{
	echo "${.sh.pid}" >>$LOG
}
function producer	# as _kstat_linux: awk over a long kstat, then log_fail
{
	awk 'BEGIN { for (i = 0; i < 100000; i++) print "dbgmsg line " i }'
	typeset -i err=$?
	((err == 0)) || log_fail "producer: awk exited $err"
}
log_assert "log_fail in a pipeline's subshell does not run the cleanup there"
log_onexit cleanup
log_note "test shell pid $MAIN, $(grep SigIgn /proc/$MAIN/status)" \
    "(bit 0x1000 = SIGPIPE, 0x1000000 = SIGXFSZ ignored)"
typeset -i i
for ((i = 1; i <= 20; i++)); do
	producer | grep -q "dbgmsg line 1"
done
n=$(grep -cvx "$MAIN" $LOG)
log_note "of 20 pipelines, $n ran the test's cleanup in the pipeline's" \
    "subshell: $(tr '\n' ' ' <$LOG)"
((n == 0)) || log_fail "the cleanup ran $n times in a pipeline subshell"
log_pass "the cleanup never ran in a pipeline subshell"
