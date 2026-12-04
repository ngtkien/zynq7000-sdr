# Shared helpers for fpga-platform hardware tests.
# Usage: BOARD_IP=192.168.5.200 . "$(dirname "$0")/../lib/board.sh"
# Auth: key auth when available, else the vendor-firmware password
# (see ssh-auth.sh for BOARD_USER / BOARD_AUTH / BOARD_PASS / FPGA_KNOWN_HOSTS).

# shellcheck source=ssh-auth.sh
. "$(dirname "${BASH_SOURCE[0]}")/ssh-auth.sh"

SSH=(ssh "${FPGA_SSH_OPTS[@]}" "$BOARD_USER@$BOARD_IP")

bsh() { "${SSH[@]}" "$@"; }                # run a command on the board
pass() { echo "PASS: $1"; PASSCOUNT=$((PASSCOUNT+1)); }
fail() { echo "FAIL: $1"; FAILCOUNT=$((FAILCOUNT+1)); }
check() { # check <description> <command-that-must-succeed-on-board>
  if bsh "$2" >/dev/null 2>&1; then pass "$1"; else fail "$1"; fi
}
summary() {
  echo "---"
  echo "passed: ${PASSCOUNT:-0}  failed: ${FAILCOUNT:-0}"
  [ "${FAILCOUNT:-0}" -eq 0 ]
}
