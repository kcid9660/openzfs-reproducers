#!/bin/bash
# payload.sh PART OUTDIR [REPO SHA CONFIGURE...]   (the target's builder, root)
# The build-time payload of a "ZTS through test-runner -L" reproducer
# (docs/reproducer-format.md, "Payloads"): what the demo needs to run a ZTS
# test the way zfs-tests.sh runs it by default, through that build's own
# test runner with the -L leak check (zfs_hygiene.py).
#   common          nothing
#   repro | fixed   from that build's commit (REPO@SHA):
#     OUTDIR/zts/PART/      the ZTS scripts the test needs, packed by the
#                           builder's own zts-pack.sh (as for KIND=zts)
#     OUTDIR/test-runner.py tests/test-runner/bin/test-runner.py.in with
#                           configure's one substitution (@PYTHON_SHEBANG@)
#     OUTDIR/zts-lib.sh     the builder's zts-run.sh without its main call:
#                           its environment (loop devices, constrained PATH,
#                           default.cfg, the end-state dump before a test's
#                           cleanup) and its oops watcher, for demo.sh
# The test is ZTS_TESTS in reproducer.conf.
set -euo pipefail
PART=${1:?part} O=${2:?outdir}
mkdir -p "$O"
[ "$PART" = common ] && exit 0
REPO=${3:?repo} SHA=${4:?sha}
H=$(cd "$(dirname "$0")" && pwd)
B=/src/builder/in
W=$(mktemp -d /tmp/payload.XXXXXX)
grep -E '^(ZTS_TESTS)=' "$H/reproducer.conf" >"$W/rc"
echo "BUILD_$PART='$REPO@$SHA'" >"$W/res"
bash "$B/zts-pack.sh" "$W/rc" "$O" "$W/res"
U=${REPO#https://github.com/}; U=${U%.git}
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retry $i: $*" >&2; sleep $((i * 15)); done; return 1; }
retry curl -fsSL "https://raw.githubusercontent.com/$U/$SHA/tests/test-runner/bin/test-runner.py.in" -o "$W/tr.in"
sed 's|@PYTHON_SHEBANG@|python3|' "$W/tr.in" >"$O/test-runner.py"; chmod 755 "$O/test-runner.py"
# zts-run.sh as a library: the scripts' directory from the demo, no main
sed -e 's|^S=/demo/zts/\$build$|S=${ZTS_S:?}|' -e '/^main "\$@"$/,$d' "$B/zts-run.sh" >"$O/zts-lib.sh"
grep -q '^S=\${ZTS_S:?}$' "$O/zts-lib.sh" && grep -q '^zts_env()' "$O/zts-lib.sh" && ! grep -q '^main "\$@"' "$O/zts-lib.sh" ||
    { echo "payload: zts-run.sh changed shape" >&2; exit 1; }
echo "$PART: the ZTS scripts (builder/in/zts-pack.sh) and tests/test-runner/bin/test-runner.py.in of $REPO@$SHA; builder/in/zts-run.sh as a library" >"$O/SOURCES.txt"
rm -f "$W"/rc "$W"/res "$W"/tr.in; rmdir "$W"
