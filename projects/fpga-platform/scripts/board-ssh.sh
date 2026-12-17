#!/usr/bin/env bash
# Run one board command with the same host pins and authentication as deployment.
set -euo pipefail
[[ $# == 1 ]] || exit 2
source "$(dirname "${BASH_SOURCE[0]}")/../tests/lib/ssh-auth.sh"
ssh "${FPGA_SSH_OPTS[@]}" -- "$BOARD_USER@$BOARD_IP" "$1"
