#!/bin/bash
# payload.sh PART OUTDIR [REPO SHA CONFIGURE...]   (the target's builder, root)
# The build-time payload of oracleloyall/test-runner-restore-sigpipe
# (docs/reproducer-format.md, "Payloads").
#   common          nothing (the demo needs only each build's files)
#   repro | fixed   from that build's commit (REPO@SHA): OUTDIR/test-runner.py
#                   (tests/test-runner/bin/test-runner.py.in with configure's
#                   one substitution, @PYTHON_SHEBANG@ -> python3), and
#                   OUTDIR/logapi.shlib
#                   (tests/test-runner/include/logapi.shlib), the ZTS log functions
#                   (log_fail, log_onexit, ...) the demo's test uses.
set -euo pipefail
PART=${1:?part} O=${2:?outdir}
mkdir -p "$O"
[ "$PART" = common ] && exit 0
REPO=${3:?repo} SHA=${4:?sha}
U=${REPO#https://github.com/}; U=${U%.git}
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retry $i: $*" >&2; sleep $((i * 15)); done; return 1; }
command -v curl >/dev/null || { retry apt-get update -qq && retry apt-get install -y -qq curl >/dev/null; }
get() { retry curl -fsSL "https://raw.githubusercontent.com/$U/$SHA/$1" -o "$2"; }
get tests/test-runner/bin/test-runner.py.in "$O/test-runner.py.in"
sed 's|@PYTHON_SHEBANG@|python3|' "$O/test-runner.py.in" >"$O/test-runner.py"
rm -f "$O/test-runner.py.in"; chmod 755 "$O/test-runner.py"
get tests/test-runner/include/logapi.shlib "$O/logapi.shlib"
echo "$PART: tests/test-runner/bin/test-runner.py.in (@PYTHON_SHEBANG@ -> python3), tests/test-runner/include/logapi.shlib of $REPO@$SHA" >"$O/SOURCES.txt"
