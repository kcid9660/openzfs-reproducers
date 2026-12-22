#!/bin/ksh
# The probe: a one-line test run by the same test runner, before the real
# test. It prints the SigIgn mask of its test shell (bit 0x1000: SIGPIPE
# ignored, 0x1000000: SIGXFSZ ignored).
grep SigIgn /proc/$$/status
exit 0
