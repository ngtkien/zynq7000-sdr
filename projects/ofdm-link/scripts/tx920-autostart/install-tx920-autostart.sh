#!/usr/bin/env bash
# Deploy the autonomous 920 MHz OFDM TX package onto PlutoSky TX board (.201).
# Defaults strictly to 192.168.5.201 and refuses 192.168.5.200 unless overridden.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"

TARGET_IP="${TARGET_IP:-192.168.5.201}"
ALLOW_RX_TARGET="${ALLOW_RX_TARGET:-0}"
KNOWN_HOSTS="${KNOWN_HOSTS:-$REPO_ROOT/output/fpga-platform/board_known_hosts}"

BITSTREAM="${BITSTREAM:-$REPO_ROOT/output/fpga-platform/plutosky_7020-ofdm_trx_siso/release/system_top.bit.bin}"
SDR_NODE_CTL="${SDR_NODE_CTL:-$REPO_ROOT/projects/fpga-platform/target/sdr-node-ctl}"
TX_DAEMON_ARM="${TX_DAEMON_ARM:-/tmp/pluto_ofdm_tx_daemon_arm}"
OLRV_CLIP="${OLRV_CLIP:-/tmp/olrv_920_720p.bin}"

if [[ "$TARGET_IP" == "192.168.5.200" && "$ALLOW_RX_TARGET" != "1" ]]; then
  echo "ERROR: refusing to touch RX board 192.168.5.200 (set ALLOW_RX_TARGET=1 to override)." >&2
  exit 1
fi

for f in "$BITSTREAM" "$SDR_NODE_CTL" "$TX_DAEMON_ARM" "$OLRV_CLIP" \
         "$SCRIPT_DIR/tx920.conf" "$SCRIPT_DIR/autorun.sh" \
         "$SCRIPT_DIR/tx920-start.sh" "$SCRIPT_DIR/tx920-ctl.sh"; do
  if [[ ! -f "$f" ]]; then
    echo "ERROR: required file not found: $f" >&2
    exit 1
  fi
done

echo "[install-tx920] Staging package to $TARGET_IP..."

BOARD_IP=$TARGET_IP
BOARD_USER=root
BOARD_PASS=${PLUTO_PASS:-${BOARD_PASS:-}}
FPGA_KNOWN_HOSTS=$KNOWN_HOSTS
source "$REPO_ROOT/projects/fpga-platform/tests/lib/ssh-auth.sh"

remote() { ssh "${FPGA_SSH_OPTS[@]}" "root@$TARGET_IP" "$@"; }
upload() { scp -O "${FPGA_SSH_OPTS[@]}" "$1" "root@$TARGET_IP:$2"; }

mount_dir=/tmp/tx920_install
dest=$mount_dir/tx920
remote "set -e; mkdir -p $mount_dir; mount -o rw /dev/mmcblk0p1 $mount_dir"
cleanup() {
  remote "sync; umount $mount_dir && rmdir $mount_dir" || echo "Check SD mount on $TARGET_IP" >&2
  fpga_ssh_cleanup
}
trap cleanup EXIT
remote "mkdir -p $dest"
upload "$BITSTREAM" "$dest/fpga_plutosky_7020_ofdm_trx_siso.bit.bin"
upload "$SDR_NODE_CTL" "$dest/sdr-node-ctl"
upload "$TX_DAEMON_ARM" "$dest/pluto_ofdm_tx_daemon"
upload "$OLRV_CLIP" "$dest/olrv_920_720p.bin"
for name in tx920-start.sh tx920-ctl.sh tx920.conf; do
  upload "$SCRIPT_DIR/$name" "$dest/$name"
done
remote "set -e; ls -lh $dest; sync; umount $mount_dir"
trap fpga_ssh_cleanup EXIT
remote "rmdir $mount_dir"
upload "$SCRIPT_DIR/autorun.sh" /mnt/jffs2/autorun.sh.new
remote 'set -e; cd /mnt/jffs2; chmod 0755 autorun.sh.new; if [ -f autorun.sh ]; then cp -p autorun.sh autorun.sh.bak; fi; mv autorun.sh.new autorun.sh; sync'
echo "[install-tx920] Installation completed cleanly on $TARGET_IP."
