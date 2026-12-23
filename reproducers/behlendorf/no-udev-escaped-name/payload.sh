#!/bin/bash
# payload.sh PART OUT [REPO SHA CONFIGURE...]: each build's own systemd units,
# preset, udev rules, generator and zedlets (docs/systemd-base.md); the fixed
# image's units have suggested.patch applied
set -euo pipefail
[ "$1" = common ] && { echo "nothing in common" >"$2/README"; exit 0; }
[ "$1" = fixed ] && export PATCH=$(cd "$(dirname "$0")" && pwd)/suggested.patch
shift; exec bash /src/builder/in/systemd-units.sh "$@"
