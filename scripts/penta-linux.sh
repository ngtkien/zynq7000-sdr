#!/usr/bin/env bash
# Build the ZedBoard PetaLinux 2022.2 console image from the zed_fmcs2 XSA,
# locally or on <build-machine>.
#
# The build is split into steps that mirror the AMD Linux build flow:
#
#   create       petalinux-create project from the zynq template
#   config       import the zed_fmcs2 XSA hardware description
#   config-adi   stage ADI kernel/devicetree integration for AD9361 (see docs)
#   fsbl         petalinux-build -c bootloader    (step 1a: first-stage boot loader)
#   uboot        petalinux-build -c u-boot        (step 1b: U-Boot)
#   kernel       petalinux-build -c kernel        (step 2: Linux kernel)
#   devicetree   petalinux-build -c device-tree
#   rootfs       petalinux-build -c rootfs        (step 3: root filesystem)
#   build        petalinux-build (all components in one pass)
#   package      petalinux-package --boot -> BOOT.BIN
#   stage        copy images/linux artifacts into output/petalinux
#   all          create + config + build + package + stage
#
# Usage:
#   scripts/penta-linux.sh [--remote] <step> [work-directory]
#
# --remote rsyncs the inputs to <build-machine>, runs the step there, and
# pulls output/petalinux/ back. PetaLinux + Vivado settings come from
# build-machine.env (PETALINUX_SETTINGS, VIVADO_SETTINGS, PETALINUX_WORK).
#
# Note: Zynq-7000 has no ARM Trusted Firmware stage; the boot chain is
# BootROM -> FSBL -> U-Boot -> Linux. ATF exists only on ZynqMP/Versal.
# See docs/petalinux-build-workflow.md for the full step-by-step guide.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

PROJECT=${PETALINUX_PROJECT:-zed7020-quick}
XSA_REL=thirdparty/open-sdr/openwifi-hw-img/boards/zed_fmcs2/sdk/system_top.xsa
OUT=${OUT_DIR:-$ROOT/output/petalinux}

usage() {
  sed -n '2,29p' "$0" | sed 's/^# \?//'
  exit "${1:-0}"
}

# ---------------------------------------------------------------------------
# Remote dispatch
# ---------------------------------------------------------------------------

run_remote() {
  local step=$1 work=$2
  zed_load_env
  local ssh_host=${BUILD_MACHINE_SSH:-}
  local remote_rel=${REMOTE_ZEDBOARD_DIR:-zedboard-sdr-build}
  [[ -n "$ssh_host" ]] || zed_die "set BUILD_MACHINE_SSH in build-machine.env"
  zed_need_cmd ssh rsync
  mkdir -p "$OUT"

  zed_info "syncing inputs to <build-machine>"
  ssh "$ssh_host" "mkdir -p '$remote_rel/scripts' '$remote_rel/thirdparty/open-sdr/openwifi-hw-img/boards' '$remote_rel/output/petalinux'"
  rsync -az "$ROOT/scripts/" "$ssh_host:$remote_rel/scripts/"

  # Don't forward PETALINUX_WORK; the remote project should live under the
  # remote workspace. Use a relative work directory unless the user gave one.
  local remote_work=${work:-petalinux-work}

  local remote_env key
  remote_env=$(mktemp)
  for key in XILINX_DIR VITIS_SETTINGS VIVADO_SETTINGS PETALINUX_SETTINGS REMOTE_ZEDBOARD_DIR; do
    if [[ -n "${!key:-}" ]]; then
      printf '%s=%q\n' "$key" "${!key}" >> "$remote_env"
    fi
  done
  rsync -az "$remote_env" "$ssh_host:$remote_rel/build-machine.env"
  rm -f "$remote_env"

  rsync -az --exclude .git \
    "$ROOT/thirdparty/open-sdr/openwifi-hw-img/boards/zed_fmcs2/" \
    "$ssh_host:$remote_rel/thirdparty/open-sdr/openwifi-hw-img/boards/zed_fmcs2/"

  zed_info "running penta-linux $step on <build-machine>"
  ssh "$ssh_host" bash -s -- "$remote_rel" "$step" "$remote_work" <<'REMOTE_EOF'
set -euo pipefail
remote_rel=$1
step=$2
work=$3
cd "$remote_rel"
bash scripts/penta-linux.sh "$step" "$work"
REMOTE_EOF

  zed_info "pulling output/petalinux from <build-machine>"
  rsync -az "$ssh_host:$remote_rel/output/petalinux/" "$OUT/"
  zed_info "remote $step complete"
}

# ---------------------------------------------------------------------------
# Local steps
# ---------------------------------------------------------------------------

pln_setup() {
  zed_load_env
  WORK=${WORK:-${PETALINUX_WORK:-"$HOME/zed7020-petalinux"}}
  XSA=$ROOT/$XSA_REL
  [[ -f "$XSA" ]] || zed_die "missing XSA: $XSA (run scripts/sync-repos.py thirdparty/open-sdr/openwifi-hw-img)"
  [[ -n "${PETALINUX_SETTINGS:-}" && -f "${PETALINUX_SETTINGS:-}" ]] || \
    zed_die "set PETALINUX_SETTINGS in build-machine.env"
  set +u
  # shellcheck disable=SC1090
  source "$PETALINUX_SETTINGS"
  if [[ -n "${VIVADO_SETTINGS:-}" && -f "${VIVADO_SETTINGS:-}" ]]; then
    # shellcheck disable=SC1090
    source "$VIVADO_SETTINGS"
  fi
  set -u
  PROOT=$WORK/$PROJECT
}

step_create() {
  pln_setup
  mkdir -p "$WORK"
  if [[ -d "$PROOT" ]]; then
    zed_info "project exists: $PROOT"
  else
    zed_info "creating PetaLinux project $PROJECT in $WORK"
    (cd "$WORK" && petalinux-create -t project -n "$PROJECT" --template zynq)
  fi
}

step_config() {
  pln_setup
  [[ -d "$PROOT" ]] || zed_die "project missing; run '$0 create' first"
  cd "$PROOT"
  if [[ ! -f project-spec/configs/config ]]; then
    if [[ ! -t 0 ]]; then
      zed_die "first petalinux-config is interactive (root password); run in a terminal on the build host"
    fi
    petalinux-config --get-hw-description="$(dirname "$XSA")"
  else
    petalinux-config --get-hw-description="$(dirname "$XSA")" --silentconfig
  fi
  zed_info "hardware description imported from $(dirname "$XSA")"
}

# Stage the file-based parts of the ADI kernel integration. The menuconfig
# selection itself is interactive; docs/petalinux-build-workflow.md step 3
# explains the two supported methods (meta-adi layers or ext-local-src).
step_config_adi() {
  pln_setup
  [[ -d "$PROOT" ]] || zed_die "project missing; run '$0 create' first"
  local meta_adi=${META_ADI_DIR:-$PROOT/meta-adi}
  local branch=${META_ADI_BRANCH:-2022_R2}

  if [[ ! -d "$meta_adi" ]]; then
    zed_info "cloning meta-adi branch $branch into $meta_adi"
    git clone --depth 1 -b "$branch" https://github.com/analogdevicesinc/meta-adi.git "$meta_adi"
  fi

  # FMCOMMS2/3 on ZedBoard device tree selection (file-based, reproducible).
  local bspconf=$PROOT/project-spec/meta-user/conf/petalinuxbsp.conf
  if ! grep -q '^KERNEL_DTB=' "$bspconf" 2>/dev/null; then
    echo 'KERNEL_DTB="zynq-zed-adv7511-ad9361-fmcomms2-3"' >> "$bspconf"
    zed_info "KERNEL_DTB written to petalinuxbsp.conf"
  else
    zed_info "KERNEL_DTB already set in petalinuxbsp.conf"
  fi

  cat <<EOF
zed-build: meta-adi staged. Finish the interactive part once per project:
  1. cd $PROOT && petalinux-config
  2. Yocto Settings -> User Layers:
       user layer 0 = $meta_adi/meta-adi-core
       user layer 1 = $meta_adi/meta-adi-xilinx
  3. save/exit, then: $0 build
Details: docs/petalinux-build-workflow.md (step 3)
EOF
}

step_build_component() {
  local component=$1
  pln_setup
  [[ -d "$PROOT" ]] || zed_die "project missing; run '$0 create' first"
  zed_info "petalinux-build -c $component"
  (cd "$PROOT" && petalinux-build -c "$component")
}

step_build() {
  pln_setup
  [[ -d "$PROOT" ]] || zed_die "project missing; run '$0 create' first"
  zed_info "petalinux-build (all components)"
  (cd "$PROOT" && petalinux-build)
}

step_package() {
  pln_setup
  command -v bootgen >/dev/null 2>&1 || \
    zed_die "bootgen not in PATH; source Vivado/Vitis 2022.2 settings64.sh in VIVADO_SETTINGS"
  local bit="" bit_rel f
  for f in "$PROOT/images/linux"/*.bit; do
    [[ -f "$f" ]] || continue
    bit=$f
    break
  done
  [[ -n "$bit" ]] || zed_die "no bitstream in $PROOT/images/linux; run build first"
  bit_rel="images/linux/$(basename "$bit")"
  (cd "$PROOT" && petalinux-package --boot \
    --fsbl images/linux/zynq_fsbl.elf \
    --fpga "$bit_rel" \
    --u-boot images/linux/u-boot.elf \
    --force)
  [[ -f "$PROOT/images/linux/BOOT.BIN" ]] || zed_die "BOOT.BIN not produced in $PROOT/images/linux"
  zed_info "BOOT.BIN packaged in $PROOT/images/linux"
}

step_stage() {
  pln_setup
  mkdir -p "$OUT"
  local f
  for f in BOOT.BIN image.ub boot.scr zynq_fsbl.elf u-boot.elf system.dtb; do
    if [[ -f "$PROOT/images/linux/$f" ]]; then
      cp -a "$PROOT/images/linux/$f" "$OUT/"
    fi
  done
  [[ -f "$OUT/BOOT.BIN" && -f "$OUT/image.ub" ]] || \
    zed_die "BOOT.BIN/image.ub missing in $PROOT/images/linux; run build+package first"
  zed_info "staged PetaLinux images in $OUT"
}

# ---------------------------------------------------------------------------
# Argument parsing and dispatch
# ---------------------------------------------------------------------------

REMOTE=0
POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --remote) REMOTE=1; shift ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done
set -- "${POSITIONAL[@]:-}"

STEP=${1:-all}
WORK_ARG=${2:-}
[[ -n "$WORK_ARG" ]] && WORK=$WORK_ARG

case "$STEP" in
  create|config|config-adi|fsbl|uboot|kernel|devicetree|rootfs|build|package|stage|all) ;;
  -h|--help|"") usage 0 ;;
  *) usage 1 ;;
esac

if [[ "$REMOTE" == 1 ]]; then
  run_remote "$STEP" "$WORK_ARG"
  exit 0
fi

case "$STEP" in
  create) step_create ;;
  config) step_config ;;
  config-adi) step_config_adi ;;
  fsbl) step_build_component bootloader ;;
  uboot) step_build_component u-boot ;;
  kernel) step_build_component kernel ;;
  devicetree) step_build_component device-tree ;;
  rootfs) step_build_component rootfs ;;
  build) step_build ;;
  package) step_package ;;
  stage) pln_setup; step_stage ;;
  all)
    step_create
    step_config
    step_build
    step_package
    step_stage
    zed_info "done: $OUT"
    ;;
esac
