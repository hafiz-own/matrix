#!/usr/bin/env bash
# DESC: Cloud Storage (Rclone) - restore, configure, back up or check mounts
set -euo pipefail
exec "$(dirname -- "$0")/../matrix-setup-rclone.sh" "$@"
