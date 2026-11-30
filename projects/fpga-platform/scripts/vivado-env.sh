# shellcheck shell=bash
# Host Vivado/Vitis setup for fpga-platform scripts. Sources repo build-machine.env
# when present, then puts vivado (and optionally xsct/bootgen) on PATH.
#
# Optional build-machine.env:
#   VIVADO_LAUNCHER   executable that forwards all args to vivado (batch-safe wrapper)
#   VIVADO_SETTINGS   source settings64.sh when VIVADO_LAUNCHER is unset
#   XILINX_DIR        used as ${XILINX_DIR}/Vivado/settings64.sh if VIVADO_SETTINGS unset
#
# When VIVADO_LAUNCHER is set, a tiny shim named "vivado" is placed under
# output/fpga-platform/.vivado-shim so ADI Makefiles that call vivado directly still work.

_FPGA_PLATFORM_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
# shellcheck source=scripts/lib/common.sh
source "$_FPGA_PLATFORM_ROOT/scripts/lib/common.sh"
zed_load_env

_fpga_platform_vivado_shim_dir="$_FPGA_PLATFORM_ROOT/output/fpga-platform/.vivado-shim"

# Xilinx settings64 scripts reference optional env vars; avoid bash nounset failures.
_fpga_platform_source_settings_file() {
  local settings=$1
  local nounset=0
  [[ $- == *u* ]] && nounset=1
  set +u
  # shellcheck disable=SC1090
  source "$settings"
  ((nounset)) && set -u
}

_fpga_platform_source_xilinx_settings() {
  local settings=""
  if [[ -n "${VIVADO_SETTINGS:-}" && -f "${VIVADO_SETTINGS}" ]]; then
    settings=$VIVADO_SETTINGS
  elif [[ -n "${XILINX_DIR:-}" && -f "${XILINX_DIR}/Vivado/settings64.sh" ]]; then
    settings=${XILINX_DIR}/Vivado/settings64.sh
  elif [[ -f /opt/Xilinx/2026.1/Vivado/settings64.sh ]]; then
    settings=/opt/Xilinx/2026.1/Vivado/settings64.sh
  fi
  if [[ -n "$settings" ]]; then
    _fpga_platform_source_settings_file "$settings"
  fi
}

_fpga_platform_install_vivado_shim() {
  local launcher=$1
  mkdir -p "$_fpga_platform_vivado_shim_dir"
  cat >"$_fpga_platform_vivado_shim_dir/vivado" <<SH
#!/usr/bin/env bash
exec $(printf '%q' "$launcher") "\$@"
SH
  chmod +x "$_fpga_platform_vivado_shim_dir/vivado"
  export PATH="$_fpga_platform_vivado_shim_dir:$PATH"
}

fpga_platform_prepare_vivado() {
  if [[ -n "${VIVADO_LAUNCHER:-}" ]]; then
    [[ -x "$VIVADO_LAUNCHER" ]] || zed_die "VIVADO_LAUNCHER is not executable: $VIVADO_LAUNCHER"
    _fpga_platform_install_vivado_shim "$VIVADO_LAUNCHER"
  else
    _fpga_platform_source_xilinx_settings
  fi
  command -v vivado >/dev/null 2>&1 || zed_die "vivado not in PATH; set VIVADO_LAUNCHER or VIVADO_SETTINGS in build-machine.env"
}

_fpga_platform_install_vitis_shim() {
  local shimdir="$_FPGA_PLATFORM_ROOT/output/fpga-platform/.vitis-shim"
  mkdir -p "$shimdir"
  if [[ ! -x /usr/bin/xlsclients ]] && [[ ! -x /usr/local/bin/xlsclients ]]; then
    cat >"$shimdir/xlsclients" <<'SH'
#!/usr/bin/env sh
# xsct checks for xlsclients; not required for headless platform/FSBL builds.
exit 0
SH
    chmod +x "$shimdir/xlsclients"
    export PATH="$shimdir:$PATH"
  fi
}

fpga_platform_prepare_vitis_tools() {
  fpga_platform_prepare_vivado
  _fpga_platform_install_vitis_shim
  if ! command -v xsct >/dev/null 2>&1; then
    local vitis_settings=""
    if [[ -n "${XILINX_DIR:-}" && -f "${XILINX_DIR}/Vitis/settings64.sh" ]]; then
      vitis_settings=${XILINX_DIR}/Vitis/settings64.sh
    elif [[ -f /opt/Xilinx/2026.1/Vitis/settings64.sh ]]; then
      vitis_settings=/opt/Xilinx/2026.1/Vitis/settings64.sh
    fi
    if [[ -n "$vitis_settings" ]]; then
      _fpga_platform_source_settings_file "$vitis_settings"
    fi
  fi
}

# Vitis Unified IDE (Electron) native Wayland often SIGSEGV on Hyprland; force X11/XWayland.
fpga_platform_vitis_gui_env() {
  if [[ "${XDG_SESSION_TYPE:-}" == wayland ]] || [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
    export ELECTRON_OZONE_PLATFORM_HINT=x11
  fi
}

# Launch Vitis IDE like $XILINX_VITIS/bin/vitis -w, with Wayland-safe ozone flags.
fpga_platform_vitis_open_workspace() {
  local ws
  ws=$(readlink -mf "$1")
  fpga_platform_vitis_gui_env
  local vitis_root="${XILINX_VITIS:-}"
  if [[ -z "$vitis_root" ]]; then
    if [[ -n "${XILINX_DIR:-}" && -d "${XILINX_DIR}/Vitis" ]]; then
      vitis_root=${XILINX_DIR}/Vitis
    else
      vitis_root=/opt/Xilinx/2026.1/Vitis
    fi
  fi
  local ide="$vitis_root/ide/electron-app/lnx64/vitis-ide"
  [[ -x "$ide" ]] || zed_die "Vitis IDE not found: $ide"
  setsid "$ide" --no-sandbox --ozone-platform=x11 --log-level=debug "$ws" >/dev/null 2>&1 &
}