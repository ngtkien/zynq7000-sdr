#!/usr/bin/env bash
# Unified host-to-target runtime FPGA loader for PlutoSky 7020 and ZedBoard + AD-FMCOMMS2/3.
# Verifies board/part identity (clg400 vs clg484) before flashing fpga_manager,
# deploys portable target/sdr-node-ctl, and safely rebinds ADI IIO drivers.
#
# Usage:
#   load-fpga.sh --ip <board_ip> [--board <plutosky_7020|zedboard_fmcomms2>] \
#                [--profile <bypass|dfe_rf|sa_fft|sa_fft8k|ofdm_phy|ofdm_trx_siso|ofdm_tx_mimo|ofdm_rx_mimo>] \
#                [--bit <path/to/system_top.bit.bin>] [--user root]
#
# Environment fallbacks:
#   BOARD_IP, BOARD_USER (default: root), BOARD_PASS (default: analog)
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/../../.." && pwd)

BOARD_IP=${BOARD_IP:-}
BOARD_USER=${BOARD_USER:-root}
BOARD=""
PROFILE=${FPGA_PLATFORM_PROFILE:-bypass}
BIT_PATH=""

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \?//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ip)      BOARD_IP=${2:?missing IP}; shift 2 ;;
    --user)    BOARD_USER=${2:?missing user}; shift 2 ;;
    --board)   BOARD=${2:?missing board}; shift 2 ;;
    --profile) PROFILE=${2:?missing profile}; shift 2 ;;
    --bit)     BIT_PATH=${2:?missing .bit.bin path}; shift 2 ;;
    -h|--help) usage 0 ;;
    *)
      if [[ -z "$BIT_PATH" && -f "$1" ]]; then
        BIT_PATH="$1"
        shift
      else
        echo "load-fpga.sh: unknown argument: $1" >&2
        exit 2
      fi
      ;;
  esac
done

[[ -n "$BOARD_IP" ]] || { echo "load-fpga.sh: set --ip <board_ip> or BOARD_IP" >&2; exit 2; }

TARGET_CTL="$ROOT/projects/fpga-platform/target/sdr-node-ctl"
[[ -f "$TARGET_CTL" ]] || { echo "missing target control utility: $TARGET_CTL" >&2; exit 1; }

FPGA_SSH_TIMEOUT=${FPGA_SSH_TIMEOUT:-10}
# shellcheck source=../tests/lib/ssh-auth.sh
. "$SCRIPT_DIR/../tests/lib/ssh-auth.sh"

SSH=(ssh "${FPGA_SSH_OPTS[@]}"
     -o ServerAliveInterval=2 -o ServerAliveCountMax=60
     "$BOARD_USER@$BOARD_IP")
SCP=(scp -O "${FPGA_SSH_OPTS[@]}")

echo "== probe target & deploy sdr-node-ctl on $BOARD_IP"
"${SCP[@]}" "$TARGET_CTL" "$BOARD_USER@$BOARD_IP:/tmp/sdr-node-ctl"
STATUS_JSON=$("${SSH[@]}" "chmod +x /tmp/sdr-node-ctl && /tmp/sdr-node-ctl status --json")

DETECTED_BOARD=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("board_family","unknown"))' "$STATUS_JSON")
DETECTED_PART=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("expected_part","unknown"))' "$STATUS_JSON")

if [[ -z "$BOARD" ]]; then
  if [[ "$DETECTED_BOARD" == "unknown" ]]; then
    echo "load-fpga.sh: could not auto-detect board on $BOARD_IP; pass --board plutosky_7020|zedboard_fmcomms2" >&2
    exit 1
  fi
  BOARD="$DETECTED_BOARD"
elif [[ "$DETECTED_BOARD" != "unknown" && "$BOARD" != "$DETECTED_BOARD" ]]; then
  echo "load-fpga.sh: ERROR: target $BOARD_IP is '$DETECTED_BOARD' ($DETECTED_PART), refusing requested --board '$BOARD'" >&2
  exit 2
fi

if [[ -z "$BIT_PATH" ]]; then
  BIT_PATH="$ROOT/output/fpga-platform/${BOARD}-${PROFILE}/release/system_top.bit.bin"
fi
[[ -f "$BIT_PATH" ]] || { echo "load-fpga.sh: missing bit.bin: $BIT_PATH" >&2; exit 1; }

META_PATH="$(dirname "$BIT_PATH")/bitstream-meta.json"
META_BOARD="$BOARD"
META_PART=""
if [[ -f "$META_PATH" ]]; then
  META_BOARD=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("board",""))' "$META_PATH")
  META_PART=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("part",""))' "$META_PATH")
  META_PROF=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("profile",""))' "$META_PATH")
  [[ -n "$META_PROF" ]] && PROFILE="$META_PROF"
fi

if [[ -n "$META_BOARD" && "$DETECTED_BOARD" != "unknown" && "$META_BOARD" != "$DETECTED_BOARD" ]]; then
  echo "load-fpga.sh: ERROR: REFUSING CROSS-BOARD FLASH: target=${DETECTED_BOARD}, meta.board=${META_BOARD}" >&2
  exit 2
fi
if [[ -n "$META_PART" && "$DETECTED_PART" != "unknown" && "$META_PART" != *"$DETECTED_PART"* ]]; then
  echo "load-fpga.sh: ERROR: REFUSING CROSS-PART FLASH: target=${DETECTED_PART}, meta.part=${META_PART}" >&2
  exit 2
fi

REMOTE_NAME="fpga_${BOARD}_${PROFILE}.bit.bin"
echo "== copy $BIT_PATH -> $BOARD_IP:/lib/firmware/$REMOTE_NAME"
"${SCP[@]}" "$BIT_PATH" "$BOARD_USER@$BOARD_IP:/lib/firmware/$REMOTE_NAME"

PART_ARG=""
[[ -n "$META_PART" ]] && PART_ARG="--part $META_PART"
echo "== reload PL on $BOARD_IP ($BOARD / $PROFILE)"
"${SSH[@]}" "/tmp/sdr-node-ctl load-fpga '/lib/firmware/$REMOTE_NAME' --expected-board '$BOARD' --profile '$PROFILE' $PART_ARG"
echo "== done"
