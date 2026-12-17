#!/usr/bin/env bash
# Cross-compile and deploy sa_daemon to a PlutoSky board, then start it detached.
#
# Usage:
#   BOARD_IP=192.168.5.200 ./deploy-sa-daemon.sh
# Environment:
#   BOARD_USER (default root), BOARD_PASS (optional, via shared SSH helper)
#   CROSS_CC (default arm-linux-gnueabihf-gcc)
#   SA_FS_IN (default 61440000), SA_DECIM (default 6), SA_FPS (default 30)
set -euo pipefail

BOARD_IP=${BOARD_IP:?set BOARD_IP}
BOARD_USER=${BOARD_USER:-root}
CROSS_CC=${CROSS_CC:-arm-linux-gnueabihf-gcc}
SA_FS_IN=${SA_FS_IN:-61440000}
SA_DECIM=${SA_DECIM:-6}
SA_FPS=${SA_FPS:-30}

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TARGET_DIR="$ROOT/projects/fpga-platform/target"

make -B -C "$TARGET_DIR" CC="$CROSS_CC" LDFLAGS=-static >/dev/null

# shellcheck source=../tests/lib/ssh-auth.sh
. "$ROOT/projects/fpga-platform/tests/lib/ssh-auth.sh"

ssh_run() { ssh "${FPGA_SSH_OPTS[@]}" "$BOARD_USER@$BOARD_IP" "$@"; }
scp_run() { scp -O "${FPGA_SSH_OPTS[@]}" "$@"; }

ssh_run "killall sa_daemon >/dev/null 2>&1 || true; sleep 0.5"
scp_run "$TARGET_DIR/sa_daemon" "$BOARD_USER@$BOARD_IP:/tmp/sa_daemon"
ssh_run "chmod +x /tmp/sa_daemon; \
  nohup /tmp/sa_daemon -r $SA_FS_IN -d $SA_DECIM -f $SA_FPS >/tmp/sa_daemon.log 2>&1 </dev/null & \
  sleep 1; tail -3 /tmp/sa_daemon.log"

echo "sa_daemon deployed on $BOARD_IP (UDP 9902, fs_in=$SA_FS_IN, decim_log2=$SA_DECIM, fps=$SA_FPS)"
