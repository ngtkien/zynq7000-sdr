#!/usr/bin/env bash
# Build the ZedBoard zed_fmcs2 ADI Linux/Kuiper openwifi boot artifacts from
# source, locally or on <build-machine>.
#
# This is the canonical self-build path for the ADI Linux kernel. It does not
# use a prebuilt kernel image: it fetches the pinned analogdevicesinc/linux
# commit, applies the openwifi patches/configuration, builds uImage + kernel
# modules, builds the openwifi driver modules, compiles the device tree, and
# packages BOOT.BIN when Xilinx xsct/bootgen are available.
#
# Usage:
#   scripts/adi-kuiper-linux.sh [--remote] all [--skip-bootbin] [--clean-adi]
#   scripts/adi-kuiper-linux.sh [--remote] kernel|drivers|devicetree|bootbin
#   scripts/adi-kuiper-linux.sh [--remote] fetch|clean-adi
#
# Typical split workflow (no Xilinx tools on this PC):
#   scripts/adi-kuiper-linux.sh all --skip-bootbin   # kernel/modules/dtb here
#   scripts/adi-kuiper-linux.sh --remote bootbin     # BOOT.BIN on <build-machine>
#
# --remote rsyncs the inputs to <build-machine>, runs the same command there
# (without --remote), and pulls output/openwifi-boot/ back. It needs
# BUILD_MACHINE_SSH and optionally REMOTE_ZEDBOARD_DIR in build-machine.env.
#
# Useful overrides:
#   ADI_LINUX_COMMIT=<sha>          pinned ADI kernel commit
#   ADI_LINUX_SRC=<path>            default .cache/adi-linux
#   KERNEL_CONFIG=<path>            default openwifi kernel_boot/kernel_config
#   OUT_DIR=<path>                  default output/openwifi-boot
#   CROSS_COMPILE=arm-linux-gnueabihf-
#   JOBS=12
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
  sed -n '2,30p' "$0" | sed 's/^# \?//'
  exit "${1:-0}"
}

# ---------------------------------------------------------------------------
# Remote dispatch: run this same script on <build-machine> and pull output back
# ---------------------------------------------------------------------------

run_remote() {
  local mode=$1; shift
  zed_load_env
  local ssh_host=${BUILD_MACHINE_SSH:-}
  local remote_rel=${REMOTE_ZEDBOARD_DIR:-zedboard-sdr-build}
  [[ -n "$ssh_host" ]] || zed_die "set BUILD_MACHINE_SSH in build-machine.env"
  zed_need_cmd ssh rsync
  mkdir -p "$ROOT/output/openwifi-boot"

  zed_info "syncing scripts and input repositories to <build-machine>"
  ssh "$ssh_host" "mkdir -p '$remote_rel/scripts' '$remote_rel/thirdparty/open-sdr' '$remote_rel/output/openwifi-boot'"
  rsync -az "$ROOT/scripts/" "$ssh_host:$remote_rel/scripts/"
  rsync -az "$ROOT/repos.manifest.json" "$ssh_host:$remote_rel/repos.manifest.json"

  # Forward only the non-secret tool-path settings the remote side needs.
  local remote_env key
  remote_env=$(mktemp)
  for key in ADI_LINUX_COMMIT XILINX_DIR VITIS_SETTINGS VIVADO_SETTINGS REMOTE_ZEDBOARD_DIR; do
    if [[ -n "${!key:-}" ]]; then
      printf '%s=%q\n' "$key" "${!key}" >> "$remote_env"
    fi
  done
  rsync -az "$remote_env" "$ssh_host:$remote_rel/build-machine.env"
  rm -f "$remote_env"

  rsync -az --exclude .git \
    "$ROOT/thirdparty/open-sdr/openwifi/" \
    "$ssh_host:$remote_rel/thirdparty/open-sdr/openwifi/"
  rsync -az --exclude .git \
    "$ROOT/thirdparty/open-sdr/openwifi-hw-img/" \
    "$ssh_host:$remote_rel/thirdparty/open-sdr/openwifi-hw-img/"
  rsync -az "$ROOT/output/openwifi-boot/" \
    "$ssh_host:$remote_rel/output/openwifi-boot/"

  zed_info "running $mode on <build-machine>"
  ssh "$ssh_host" bash -s -- "$remote_rel" "$mode" "$@" <<'REMOTE_EOF'
set -euo pipefail
remote_rel=$1
mode=$2
shift 2
cd "$remote_rel"
bash scripts/adi-kuiper-linux.sh "$mode" "$@"
REMOTE_EOF

  zed_info "pulling output/openwifi-boot from <build-machine>"
  rsync -az "$ssh_host:$remote_rel/output/openwifi-boot/" \
    "$ROOT/output/openwifi-boot/"
  zed_info "remote $mode complete"
}

# ---------------------------------------------------------------------------
# Local build steps
# ---------------------------------------------------------------------------

BOARD=${BOARD:-zed_fmcs2}
ADI_LINUX_URL=${ADI_LINUX_URL:-https://github.com/analogdevicesinc/linux.git}
MANIFEST_ADI_COMMIT=$(python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1]))["build_pins"]["adi_linux"]["commit"])
except Exception: pass' "$ROOT/repos.manifest.json" 2>/dev/null || true)
ADI_LINUX_COMMIT=${ADI_LINUX_COMMIT:-${MANIFEST_ADI_COMMIT:-40201abd70d8f7848547a09fc7e366fba064483c}}
ADI_LINUX_SRC=${ADI_LINUX_SRC:-$ROOT/.cache/adi-linux}
OPENWIFI=${OPENWIFI_DIR:-$ROOT/thirdparty/open-sdr/openwifi}
OPENWIFI_HW_IMG=${OPENWIFI_HW_IMG_DIR:-$ROOT/thirdparty/open-sdr/openwifi-hw-img}
OUT=${OUT_DIR:-$ROOT/output/openwifi-boot}
KERNEL_CONFIG=${KERNEL_CONFIG:-$OPENWIFI/kernel_boot/kernel_config}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}
ARCH=arm
STAMP_NAME=.zed-openwifi-prepared

require_inputs() {
  [[ -d "$OPENWIFI" ]] || zed_die "missing openwifi checkout; run scripts/sync-repos.py thirdparty/open-sdr/openwifi"
  [[ -d "$OPENWIFI_HW_IMG" ]] || zed_die "missing openwifi-hw-img checkout; run scripts/sync-repos.py thirdparty/open-sdr/openwifi-hw-img"
  [[ -f "$KERNEL_CONFIG" ]] || zed_die "missing kernel config: $KERNEL_CONFIG"
}

adi_head() {
  git -C "$ADI_LINUX_SRC" rev-parse HEAD 2>/dev/null || true
}

adi_fetch() {
  mkdir -p "$(dirname "$ADI_LINUX_SRC")"

  if [[ -e "$ADI_LINUX_SRC" && ! -d "$ADI_LINUX_SRC/.git" ]]; then
    if [[ -f "$ADI_LINUX_SRC/Makefile" ]]; then
      zed_die "$ADI_LINUX_SRC is a kernel tree without git metadata; move it away or set ADI_LINUX_SRC"
    fi
    if find "$ADI_LINUX_SRC" -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
      zed_die "$ADI_LINUX_SRC exists but is not a git checkout"
    fi
  fi

  if [[ ! -d "$ADI_LINUX_SRC/.git" ]]; then
    zed_info "creating pinned ADI Linux checkout"
    git init -q "$ADI_LINUX_SRC"
    git -C "$ADI_LINUX_SRC" remote add origin "$ADI_LINUX_URL"
  fi

  if ! git -C "$ADI_LINUX_SRC" remote get-url origin >/dev/null 2>&1; then
    git -C "$ADI_LINUX_SRC" remote add origin "$ADI_LINUX_URL"
  fi

  if [[ "$(adi_head)" != "$ADI_LINUX_COMMIT" ]]; then
    zed_info "fetching ADI Linux ${ADI_LINUX_COMMIT:0:12}"
    GIT_TERMINAL_PROMPT=0 git -C "$ADI_LINUX_SRC" fetch --depth 1 origin "$ADI_LINUX_COMMIT"
    git -C "$ADI_LINUX_SRC" checkout -q --detach "$ADI_LINUX_COMMIT"
  fi

  [[ "$(adi_head)" == "$ADI_LINUX_COMMIT" ]] || zed_die "ADI Linux checkout is not at $ADI_LINUX_COMMIT"
}

adi_clean() {
  adi_fetch
  zed_info "resetting ADI Linux build tree to pinned source"
  git -C "$ADI_LINUX_SRC" reset --hard -q "$ADI_LINUX_COMMIT"
  git -C "$ADI_LINUX_SRC" clean -fdx -q
}

apply_patch_once() {
  local patch=$1 name
  name=$(basename "$patch")
  if git -C "$ADI_LINUX_SRC" apply --check "$patch" >/dev/null 2>&1; then
    git -C "$ADI_LINUX_SRC" apply "$patch"
    zed_info "applied $name"
  elif git -C "$ADI_LINUX_SRC" apply --reverse --check "$patch" >/dev/null 2>&1; then
    zed_info "$name already applied"
  else
    zed_die "$name does not apply cleanly to $ADI_LINUX_COMMIT"
  fi
}

adi_configure() {
  require_inputs
  zed_select_cross_compile

  cp -a "$KERNEL_CONFIG" "$ADI_LINUX_SRC/.config"

  local patch
  for patch in \
    "$OPENWIFI/kernel_boot/axi_hdmi_crtc.patch" \
    "$OPENWIFI/kernel_boot/ad9361_v6_12.patch" \
    "$OPENWIFI/kernel_boot/ad9361_private.patch" \
    "$OPENWIFI/kernel_boot/ad9361_conv.patch"; do
    [[ -f "$patch" ]] || zed_die "missing openwifi kernel patch: $patch"
    apply_patch_once "$patch"
  done

  (
    cd "$ADI_LINUX_SRC"
    export ARCH CROSS_COMPILE
    make olddefconfig
  )

  grep -q '^CONFIG_AD9361=y' "$ADI_LINUX_SRC/.config" || zed_die "CONFIG_AD9361=y missing after olddefconfig"
  {
    echo "commit=$ADI_LINUX_COMMIT"
    echo "config_sha256=$(sha256sum "$KERNEL_CONFIG" | awk '{print $1}')"
  } > "$ADI_LINUX_SRC/$STAMP_NAME"
}

adi_prepare() {
  adi_fetch
  if [[ "${CLEAN_ADI:-0}" == 1 ]]; then
    adi_clean
  fi

  if [[ ! -f "$ADI_LINUX_SRC/$STAMP_NAME" || ! -f "$ADI_LINUX_SRC/.config" ]]; then
    if ! git -C "$ADI_LINUX_SRC" diff --quiet --exit-code 2>/dev/null; then
      zed_die "$ADI_LINUX_SRC has tracked edits but no $STAMP_NAME; use --clean-adi to reset it"
    fi
    adi_configure
  fi
}

stage_kernel_outputs() {
  mkdir -p "$OUT/modules/kernel"
  rm -rf "$OUT/modules/kernel"
  mkdir -p "$OUT/modules/kernel"

  cp -a "$ADI_LINUX_SRC/arch/arm/boot/zImage" "$OUT/zImage"
  cp -a "$ADI_LINUX_SRC/arch/arm/boot/uImage" "$OUT/uImage"
  cp -a "$ADI_LINUX_SRC/.config" "$OUT/kernel.config"
  [[ -f "$ADI_LINUX_SRC/System.map" ]] && cp -a "$ADI_LINUX_SRC/System.map" "$OUT/System.map"

  local meta
  for meta in Module.symvers modules.builtin modules.builtin.modinfo modules.order; do
    [[ -f "$ADI_LINUX_SRC/$meta" ]] && cp -a "$ADI_LINUX_SRC/$meta" "$OUT/modules/kernel/$meta"
  done

  local ko
  while IFS= read -r -d '' ko; do
    cp -a "$ko" "$OUT/modules/kernel/"
  done < <(find "$ADI_LINUX_SRC" -type f -name '*.ko' -print0)
}

build_kernel() {
  require_inputs
  adi_prepare
  zed_select_cross_compile
  zed_info "building ADI Linux kernel with ${CROSS_COMPILE}gcc (${JOBS} jobs)"

  (
    cd "$ADI_LINUX_SRC"
    export ARCH CROSS_COMPILE
    make -j"$JOBS" zImage
    make -j"$JOBS" modules
  )

  python3 "$SCRIPT_DIR/lib/zimage_to_uimage.py" \
    --load 0x8000 --entry 0x8000 --name Linux \
    "$ADI_LINUX_SRC/arch/arm/boot/zImage" \
    "$ADI_LINUX_SRC/arch/arm/boot/uImage"

  mkdir -p "$OUT"
  stage_kernel_outputs
  zed_info "kernel staged in $OUT"
}

build_drivers() {
  require_inputs
  adi_prepare
  zed_select_cross_compile

  [[ -f "$ADI_LINUX_SRC/Module.symvers" ]] || zed_die "Module.symvers missing; run '$0 kernel' first"

  local driver=$OPENWIFI/driver
  local rev d
  rev=$(git -C "$OPENWIFI" log -1 --pretty=%h 2>/dev/null || echo FFFFFFFF)
  echo "#define USE_NEW_RX_INTERRUPT 1" > "$driver/pre_def.h"
  echo "#define GIT_REV 0x$rev" > "$driver/git_rev.h"

  zed_info "building openwifi driver modules"
  if [[ "${DRIVER_CLEAN:-1}" == 1 ]]; then
    for d in openofdm_tx openofdm_rx tx_intf rx_intf xpu side_ch .; do
      make -C "$ADI_LINUX_SRC" M="$driver/$d" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" clean >/dev/null 2>&1 || true
    done
  fi

  for d in openofdm_tx openofdm_rx tx_intf rx_intf xpu side_ch; do
    make -C "$ADI_LINUX_SRC" M="$driver/$d" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS" modules
  done
  make -C "$ADI_LINUX_SRC" M="$driver" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS" modules

  rm -rf "$OUT/modules/openwifi"
  mkdir -p "$OUT/modules/openwifi"
  while IFS= read -r -d '' ko; do
    cp -a "$ko" "$OUT/modules/openwifi/"
  done < <(find "$driver" -type f -name '*.ko' -print0)

  zed_info "openwifi modules staged in $OUT/modules/openwifi"
}

build_devicetree() {
  require_inputs
  local dts=$OPENWIFI/kernel_boot/boards/$BOARD/devicetree.dts
  local dtc_bin=${DTC:-dtc}
  [[ -f "$dts" ]] || zed_die "missing $dts"

  if ! command -v "$dtc_bin" >/dev/null 2>&1; then
    if [[ -x "$ADI_LINUX_SRC/scripts/dtc/dtc" ]]; then
      dtc_bin=$ADI_LINUX_SRC/scripts/dtc/dtc
    else
      zed_die "missing device-tree compiler (dtc)"
    fi
  fi

  mkdir -p "$OUT"
  "$dtc_bin" -I dts -O dtb -o "$OUT/devicetree.dtb" "$dts"
  cp -a "$dts" "$OUT/devicetree.dts"
  zed_info "device tree staged in $OUT"
}

source_xilinx_settings() {
  local settings
  for settings in \
    "${VITIS_SETTINGS:-}" \
    "${VIVADO_SETTINGS:-}" \
    "${XILINX_DIR:+${XILINX_DIR}/Vitis/2022.2/settings64.sh}" \
    "${XILINX_DIR:+${XILINX_DIR}/Vitis/settings64.sh}" \
    "${XILINX_DIR:+${XILINX_DIR}/Vivado/settings64.sh}"; do
    [[ -n "$settings" && -f "$settings" ]] || continue
    set +u
    # shellcheck disable=SC1090
    source "$settings"
    set -u
  done
}

build_bootbin() {
  require_inputs
  zed_load_env
  source_xilinx_settings

  command -v xsct >/dev/null 2>&1 || zed_die "xsct is not in PATH; use '$0 --remote bootbin' to build on <build-machine>"
  command -v bootgen >/dev/null 2>&1 || zed_die "bootgen is not in PATH; use '$0 --remote bootbin' to build on <build-machine>"
  zed_need_cmd unzip

  local xsa=$OPENWIFI_HW_IMG/boards/$BOARD/sdk/system_top.xsa
  local uboot=$OPENWIFI/kernel_boot/boards/$BOARD/u-boot.elf
  [[ -f "$xsa" ]] || zed_die "missing XSA: $xsa"
  [[ -f "$uboot" ]] || zed_die "missing U-Boot ELF: $uboot"

  mkdir -p "$OUT"
  local work=$OUT/.bootbin-work
  local bitwork=$OUT/.bitbin-work
  rm -rf "$work" "$bitwork"
  mkdir -p "$work" "$bitwork"
  cp -a "$xsa" "$work/system_top.xsa"

  zed_info "generating FSBL and BOOT.BIN"
  (
    cd "$work"
    "$OPENWIFI/kernel_boot/build_boot_bin.sh" system_top.xsa "$uboot"
  )
  cp -a "$work/output_boot_bin/BOOT.BIN" "$OUT/BOOT.BIN"

  zed_info "generating system_top.bit.bin for runtime FPGA reload"
  (
    cd "$bitwork"
    unzip -q -o "$xsa" system_top.bit
    cat > fpga_bit_to_bin.bif <<'EOF'
all:
{
system_top.bit
}
EOF
    bootgen -image fpga_bit_to_bin.bif -arch zynq -process_bitstream bin -w
  )
  cp -a "$bitwork/system_top.bit.bin" "$OUT/system_top.bit.bin"
  rm -rf "$work" "$bitwork"
  zed_info "BOOT.BIN staged in $OUT"
}

write_manifest() {
  mkdir -p "$OUT"
  {
    echo "board=$BOARD"
    echo "adi_linux_commit=$ADI_LINUX_COMMIT"
    echo "openwifi_commit=$(git -C "$OPENWIFI" rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "openwifi_hw_img_commit=$(git -C "$OPENWIFI_HW_IMG" rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "kernel_config_sha256=$(sha256sum "$KERNEL_CONFIG" | awk '{print $1}')"
    echo "cross_compile=${CROSS_COMPILE:-}"
    echo "built_at=$(date -Is)"
  } > "$OUT/build-manifest.txt"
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
set -- "${POSITIONAL[@]}"

CMD=${1:-all}
if [[ $# -gt 0 ]]; then
  shift
fi
SKIP_BOOTBIN=0
CLEAN_ADI=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-bootbin) SKIP_BOOTBIN=1; shift ;;
    --clean-adi) CLEAN_ADI=1; shift ;;
    --jobs)
      [[ $# -ge 2 && "$2" =~ ^[0-9]+$ ]] || zed_die "$1 requires a positive integer"
      JOBS=$2; shift 2 ;;
    -h|--help) usage 0 ;;
    *) zed_die "unknown option: $1" ;;
  esac
done
export CLEAN_ADI

case "$CMD" in
  all|kernel|drivers|devicetree|bootbin|fetch|clean-adi) ;;
  -h|--help) usage 0 ;;
  *) usage 1 ;;
esac

if [[ "$REMOTE" == 1 ]]; then
  args=()
  [[ "$SKIP_BOOTBIN" == 1 ]] && args+=(--skip-bootbin)
  [[ "$CLEAN_ADI" == 1 ]] && args+=(--clean-adi)
  args+=(--jobs "$JOBS")
  run_remote "$CMD" "${args[@]}"
  exit 0
fi

zed_load_env

case "$CMD" in
  fetch) adi_fetch ;;
  clean-adi) adi_clean ;;
  kernel) build_kernel; write_manifest ;;
  drivers) build_drivers; write_manifest ;;
  devicetree) build_devicetree; write_manifest ;;
  bootbin) build_bootbin; write_manifest ;;
  all)
    build_kernel
    build_drivers
    build_devicetree
    if [[ "$SKIP_BOOTBIN" == 0 ]]; then
      build_bootbin
    else
      zed_info "skipping BOOT.BIN (--skip-bootbin)"
    fi
    write_manifest
    zed_info "done: $OUT"
    ;;
esac
