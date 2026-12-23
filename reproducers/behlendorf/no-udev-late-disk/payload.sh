#!/bin/bash
# payload.sh PART OUT [REPO SHA CONFIGURE...]: each build's own systemd units,
# preset, udev rules, generator and zedlets (docs/systemd-base.md)
set -euo pipefail
[ "$1" = common ] && { echo "nothing in common" >"$2/README"; exit 0; }
shift; exec bash /src/builder/in/systemd-units.sh "$@"
