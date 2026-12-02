# Shared helpers for fpga-platform hardware tests.
# Usage: BOARD_IP=192.168.5.200 . "$(dirname "$0")/../lib/board.sh"
# Vendor firmware ssh: root/analog. Override with BOARD_USER/BOARD_PASS if needed.

BOARD_IP=${BOARD_IP:?set BOARD_IP to the target board address}
BOARD_USER=${BOARD_USER:-root}
BOARD_PASS=${BOARD_PASS:-analog}
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR -o PreferredAuthentications=password -o PubkeyAuthentication=no"

# Password auth without sshpass: SSH_ASKPASS helper (Fishball/handoff pattern).
if [[ -z "${SSH_ASKPASS:-}" ]]; then
  _fpga_ask=$(mktemp)
  printf '%s\n' '#!/bin/sh' "echo ${BOARD_PASS}" >"$_fpga_ask"
  chmod 700 "$_fpga_ask"
  export SSH_ASKPASS=$_fpga_ask SSH_ASKPASS_REQUIRE=force DISPLAY=${DISPLAY:-:0}
fi

SSH="ssh $SSH_OPTS $BOARD_USER@$BOARD_IP"

bsh() { $SSH "$@"; }                       # run a command on the board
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
