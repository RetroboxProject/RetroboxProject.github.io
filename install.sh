#!/usr/bin/env bash
# The short address of Retrobox's installer, which is in retrobox-core:
#
#   curl -fsSL https://retroboxproject.github.io/install.sh | bash
#   curl -fsSL https://retroboxproject.github.io/install.sh | bash -s -- --help
set -euo pipefail

installer="$(curl -fsSL https://raw.githubusercontent.com/RetroboxProject/retrobox-core/main/install.sh)"
exec bash -c "${installer}" install.sh "$@"
