#!/usr/bin/env bash
# Open a fpga-platform vitis-workspace in Vitis Unified IDE (2026.1).
# Usage: vitis-gui.sh [path/to/vitis-workspace]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=projects/fpga-platform/scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vitis_tools

WS=${1:-}
if [[ -z "$WS" ]]; then
  echo "usage: $0 <vitis-workspace-dir>" >&2
  exit 1
fi
[[ -d "$WS" ]] || zed_die "not a directory: $WS"

fpga_platform_vitis_open_workspace "$WS"
echo "Vitis IDE starting (XWayland on Wayland sessions). Workspace: $(readlink -mf "$WS")"