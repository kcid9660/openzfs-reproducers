#!/usr/bin/env ksh
# leave_process: leaves a process running in its process group, which the
# runner's -L leak check (#20085) must report: the runner records the test's
# process group (RECORD_PGID) and passes it to the check.
. $ZTS_LIB/logapi.shlib
sleep 300 </dev/null >/dev/null 2>&1 &
log_note "left sleep 300 running, pid $!, process group $(ps -o pgid= -p $! 2>/dev/null || awk '{print $5}' /proc/$!/stat)"
log_pass "left a process behind"
