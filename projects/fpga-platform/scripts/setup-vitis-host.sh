#!/usr/bin/env bash
# Fix common Vitis 2026.1 host issues on minimal Linux desktops (e.g. Arch/CachyOS).
# - xlsclients: required by Xilinx xsct unless -nodisp; optional package xorg-xlsclients
# - Stub in ~/.local/bin when the package is not installed (batch/headless OK)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
BIN="${HOME}/.local/bin"
mkdir -p "$BIN"

if command -v xlsclients >/dev/null 2>&1; then
  echo "ok: xlsclients already on PATH ($(command -v xlsclients))"
else
  cat >"$BIN/xlsclients" <<'SH'
#!/usr/bin/env sh
# Xilinx tools probe xlsclients to detect a valid X11 display.
# Install the real tool when possible: pacman -S xorg-xlsclients
exit 0
SH
  chmod +x "$BIN/xlsclients"
  echo "installed stub: $BIN/xlsclients (optional: sudo pacman -S xorg-xlsclients)"
fi

# shellcheck source=projects/fpga-platform/scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vitis_tools

echo "--- smoke ---"
vitis -v
xsct_out=$(xsct -nodisp -eval 'version' 2>&1 | head -5) || true
echo "$xsct_out"
if echo "$xsct_out" | grep -qi 'XSCT is disabled'; then
  echo "note: xsct batch TCL is disabled in Vitis 2026.1 — use: vitis -s <script.py>"
  echo "      fpga-platform: projects/fpga-platform/scripts/create-vitis-workspace.sh"
fi
command -v bootgen sdtgen lopper

echo "--- GUI ---"
echo "On Hyprland/Wayland, use XWayland (stock vitis -w may SIGSEGV on native Wayland):"
echo "  projects/fpga-platform/scripts/vitis-gui.sh <path/to/vitis-workspace>"