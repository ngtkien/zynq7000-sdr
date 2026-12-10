#!/usr/bin/env bash
# Build the PlutoSky 7020 (xc7z020clg400-2 + AD9361 2R2T) PetaLinux 2022.2 / Yocto
# image layered with ADI meta-adi (2022_R2) and fpga-platform RTL profiles.
#
# Usage:
#   projects/fpga-platform/scripts/build-plutosky-bsp.sh [--profile <name>] [--remote] <step>
#
# Profiles (must already exist in output/fpga-platform/plutosky_7020-<profile>/):
#   ofdm_trx_siso (default), ofdm_rx_mimo, ofdm_phy, dfe_rf_v21, bypass
#
# Steps:
#   create       create PetaLinux zynq project
#   config       import normalized XSA, stage meta-adi 2022_R2, configure Yocto/DT/kernel/app
#   fsbl         petalinux-build -c bootloader
#   uboot        petalinux-build -c u-boot
#   devicetree   petalinux-build -c device-tree
#   kernel       petalinux-build -c kernel
#   rootfs       petalinux-build -c rootfs
#   build        petalinux-build (all components)
#   package      package BOOT.BIN for selected profile
#   all-bootbins package BOOT-<profile>.BIN for every built fpga-platform profile
#   stage        copy boot, DTB, kernel, and rootfs artifacts into output/fpga-platform/linux-bsp/plutosky_7020
#   all          create + config + build + all-bootbins + stage
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/../../.." && pwd)
# shellcheck source=scripts/lib/common.sh
source "$ROOT/scripts/lib/common.sh"

PROFILE=${PLUTOSKY_PROFILE:-ofdm_trx_siso}
FORCE_REMOTE=0
POSITIONAL=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      PROFILE=${2:?missing profile name}
      shift 2
      ;;
    --remote)
      FORCE_REMOTE=1
      shift
      ;;
    -h|--help)
      sed -n '2,23p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done
set -- "${POSITIONAL[@]:-all}"
STEP=${1:-all}

case "$STEP" in
  create|config|fsbl|uboot|devicetree|kernel|rootfs|build|package|all-bootbins|stage|all) ;;
  *) zed_die "unknown step '$STEP' (use --help)" ;;
esac

BSP_SRC_REL=projects/fpga-platform/linux-bsp/plutosky_7020
STANDALONE_SRC_REL=projects/ofdm-link/rf-demos/standalone-node
OUT_DIR=$ROOT/output/fpga-platform/linux-bsp/plutosky_7020
PROJECT=${PLUTOSKY_PLNX_PROJECT:-plutosky-7020}

zed_load_env

# Auto-dispatch to <build-machine> (e.g., petalinux-docker) when PetaLinux isn't local.
is_local_plnx=0
if [[ -n "${PETALINUX_SETTINGS:-}" && -f "${PETALINUX_SETTINGS:-}" ]] && [[ ! -e /etc/arch-release ]]; then
  is_local_plnx=1
fi
if [[ $FORCE_REMOTE -eq 1 || ( $is_local_plnx -eq 0 && -n "${BUILD_MACHINE_SSH:-}" ) ]]; then
  ssh_host=${BUILD_MACHINE_SSH:-}
  [[ -n "$ssh_host" ]] || zed_die "set BUILD_MACHINE_SSH in build-machine.env"
  zed_need_cmd ssh rsync
  remote_rel=${REMOTE_ZEDBOARD_DIR:-zedboard-sdr-build}

  zed_info "syncing BSP sources, standalone C daemons, and XSA/bitstreams to $ssh_host"
  ssh "$ssh_host" "mkdir -p '$remote_rel/projects/fpga-platform/scripts' '$remote_rel/projects/fpga-platform/target' '$remote_rel/$BSP_SRC_REL' '$remote_rel/$STANDALONE_SRC_REL' '$remote_rel/scripts/lib' '$remote_rel/output/fpga-platform/linux-bsp/plutosky_7020'"
  rsync -az "$ROOT/scripts/lib/" "$ssh_host:$remote_rel/scripts/lib/"
  rsync -az "$SCRIPT_DIR/build-plutosky-bsp.sh" "$ssh_host:$remote_rel/projects/fpga-platform/scripts/build-plutosky-bsp.sh"
  rsync -az "$ROOT/projects/fpga-platform/target/sdr-node-ctl" "$ssh_host:$remote_rel/projects/fpga-platform/target/sdr-node-ctl"
  rsync -az --delete "$ROOT/$BSP_SRC_REL/" "$ssh_host:$remote_rel/$BSP_SRC_REL/"
  rsync -az \
    "$ROOT/$STANDALONE_SRC_REL/ofdm_standalone_common.h" \
    "$ROOT/$STANDALONE_SRC_REL/pluto_ofdm_tx_daemon.c" \
    "$ROOT/$STANDALONE_SRC_REL/pluto_ofdm_rx_daemon.c" \
    "$ssh_host:$remote_rel/$STANDALONE_SRC_REL/"

  for p in bypass dfe_rf dfe_rf_v21 ofdm_phy ofdm_trx_siso ofdm_rx_mimo; do
    pdir="$ROOT/output/fpga-platform/plutosky_7020-$p"
    if [[ -d "$pdir/plutosky_7020.sdk" || -d "$pdir/release" ]]; then
      ssh "$ssh_host" "mkdir -p '$remote_rel/output/fpga-platform/plutosky_7020-$p/plutosky_7020.sdk' '$remote_rel/output/fpga-platform/plutosky_7020-$p/release'"
      if [[ -f "$pdir/plutosky_7020.sdk/system_top.xsa" ]]; then
        rsync -az "$pdir/plutosky_7020.sdk/system_top.xsa" "$ssh_host:$remote_rel/output/fpga-platform/plutosky_7020-$p/plutosky_7020.sdk/"
      fi
      if [[ -f "$pdir/release/system_top.bit.bin" ]]; then
        rsync -az "$pdir/release/system_top.bit.bin" "$ssh_host:$remote_rel/output/fpga-platform/plutosky_7020-$p/release/"
      fi
    fi
  done

  remote_env=$(mktemp)
  for key in PETALINUX_SETTINGS REMOTE_ZEDBOARD_DIR; do
    if [[ -n "${!key:-}" ]]; then
      printf '%s=%q\n' "$key" "${!key}" >> "$remote_env"
    fi
  done
  rsync -az "$remote_env" "$ssh_host:$remote_rel/build-machine.env"
  rm -f "$remote_env"

  zed_info "running build-plutosky-bsp.sh --profile $PROFILE $STEP on $ssh_host"
  ssh "$ssh_host" bash -s -- "$remote_rel" "$PROFILE" "$STEP" <<'REMOTE_EOF'
set -euo pipefail
remote_rel=$1
profile=$2
step=$3
cd "$remote_rel"
bash projects/fpga-platform/scripts/build-plutosky-bsp.sh --profile "$profile" "$step"
REMOTE_EOF

  mkdir -p "$OUT_DIR"
  zed_info "pulling artifacts from $ssh_host -> $OUT_DIR"
  rsync -az "$ssh_host:$remote_rel/output/fpga-platform/linux-bsp/plutosky_7020/" "$OUT_DIR/"
  zed_info "PlutoSky BSP remote step '$STEP' complete"
  exit 0
fi

# ---------------------------------------------------------------------------
# Local / container execution (inside Ubuntu 22.04 with PetaLinux 2022.2)
# ---------------------------------------------------------------------------
pln_setup() {
  [[ -n "${PETALINUX_SETTINGS:-}" && -f "${PETALINUX_SETTINGS:-}" ]] || \
    zed_die "PETALINUX_SETTINGS invalid (${PETALINUX_SETTINGS:-unset})"
  set +u
  # shellcheck disable=SC1090
  source "$PETALINUX_SETTINGS" >/dev/null 2>&1
  set -u
  WORK=${PETALINUX_WORK:-"$ROOT/plutosky-bsp-work"}
  PROOT="$WORK/$PROJECT"
  META_ADI="$WORK/meta-adi"
  XSA_SRC="$ROOT/output/fpga-platform/plutosky_7020-$PROFILE/plutosky_7020.sdk/system_top.xsa"
  [[ -f "$XSA_SRC" ]] || zed_die "missing XSA for profile '$PROFILE': $XSA_SRC"
}

prepare_compat_xsa() {
  local xsa_dir="$WORK/hw-xsa-$PROFILE"
  local xsa_dst="$xsa_dir/system_top.xsa"
  mkdir -p "$xsa_dir"
  zed_info "preparing 2022.2-compatible XSA wrapper from $XSA_SRC"
  python3 - "$XSA_SRC" "$xsa_dst" <<'PY'
import sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(src, 'r') as zin, zipfile.ZipFile(dst, 'w', compression=zipfile.ZIP_DEFLATED) as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename in ('xsa.xml', 'sysdef.xml'):
            txt = data.decode('utf-8', errors='replace')
            txt = txt.replace('Version="2026.1"', 'Version="2022.2"')
            txt = txt.replace('ToolVersion="2026.1"', 'ToolVersion="2022.2"')
            data = txt.encode('utf-8')
        elif item.filename == 'system.hwh':
            txt = data.decode('utf-8', errors='replace')
            txt = txt.replace('VIVADOVERSION="2026.1"', 'VIVADOVERSION="2022.2"')
            data = txt.encode('utf-8')
        zout.writestr(item, data)
PY
  COMPAT_XSA_DIR="$xsa_dir"
}

step_create() {
  pln_setup
  mkdir -p "$WORK"
  if [[ -d "$PROOT/project-spec" ]]; then
    zed_info "project exists: $PROOT"
  else
    zed_info "creating PetaLinux Zynq project $PROJECT in $WORK"
    (cd "$WORK" && petalinux-create -t project -n "$PROJECT" --template zynq)
  fi
}

stage_user_layer_files() {
  local meta_user="$PROOT/project-spec/meta-user"
  local bsp_src="$ROOT/$BSP_SRC_REL"
  local st_src="$ROOT/$STANDALONE_SRC_REL"

  # 1) Device Tree (custom clg400 AD9361 + UIO user slot + pl-delete-nodes)
  local dt_dir="$meta_user/recipes-bsp/device-tree"
  mkdir -p "$dt_dir/files"
  cp -f "$bsp_src/dts/zynq-plutosky-7020.dts" "$dt_dir/files/"
  cp -f "$bsp_src/dts/pl-delete-nodes-zynq-plutosky-7020.dtsi" "$dt_dir/files/"
  cp -f "$bsp_src/dts/system-user.dtsi" "$dt_dir/files/"
  cp -f "$bsp_src/dts/system-conf.dtsi" "$dt_dir/files/"
  cat > "$dt_dir/device-tree.bbappend" <<'EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
EXTRA_DT_FILES:append = " system-conf.dtsi pl-delete-nodes-zynq-plutosky-7020.dtsi system-user.dtsi"
SRC_URI:append = " \
    file://zynq-plutosky-7020.dts \
"
KERNEL_DTB = "zynq-plutosky-7020"
KERNEL_DTB_PATH = "${WORKDIR}"
EOF

  # 2) Kernel config fragment (AD9361 + UIO + DEVMEM + GEM0 + USB + SDHCI)
  local kern_dir="$meta_user/recipes-kernel/linux/linux-xlnx"
  mkdir -p "$kern_dir"
  cp -f "$bsp_src/kernel/plutosky-7020.cfg" "$kern_dir/plutosky-7020.cfg"
  cat > "$meta_user/recipes-kernel/linux/linux-xlnx_%.bbappend" <<'EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/${PN}:"
SRC_URI:append = " file://plutosky-7020.cfg"
EOF

  # 3) U-Boot config fragment
  local ub_dir="$meta_user/recipes-bsp/u-boot/files"
  mkdir -p "$ub_dir"
  cp -f "$bsp_src/u-boot/plutosky-uboot.cfg" "$ub_dir/plutosky-uboot.cfg"
  cat > "$meta_user/recipes-bsp/u-boot/u-boot-xlnx_%.bbappend" <<'EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI:append = " file://plutosky-uboot.cfg"
EOF

  # 4) plutosky-sdr-ctl recipe (standalone C daemons + pluto-rf-ctl + FPGA .bit.bin firmware)
  local app_dir="$meta_user/recipes-apps/plutosky-sdr-ctl"
  mkdir -p "$app_dir/files"
  cp -f "$bsp_src/recipes-apps/plutosky-sdr-ctl/plutosky-sdr-ctl.bb" "$app_dir/"
  cp -f "$bsp_src/recipes-apps/plutosky-sdr-ctl/files/pluto-rf-ctl" "$app_dir/files/"
  cp -f "$ROOT/projects/fpga-platform/target/sdr-node-ctl" "$app_dir/files/"
  cp -f "$bsp_src/recipes-apps/plutosky-sdr-ctl/files/plutosky-init" "$app_dir/files/"
  cp -f "$st_src/ofdm_standalone_common.h" "$app_dir/files/"
  cp -f "$st_src/pluto_ofdm_tx_daemon.c" "$app_dir/files/"
  cp -f "$st_src/pluto_ofdm_rx_daemon.c" "$app_dir/files/"

  local fw_uri=""
  local p name fw_file
  for p in bypass dfe_rf_v21 ofdm_phy ofdm_trx_siso ofdm_rx_mimo; do
    fw_file="$ROOT/output/fpga-platform/plutosky_7020-$p/release/system_top.bit.bin"
    if [[ -f "$fw_file" ]]; then
      name="fpga_plutosky_${p}.bit.bin"
      cp -f "$fw_file" "$app_dir/files/$name"
      fw_uri="$fw_uri file://$name"
    fi
  done
  if [[ -n "$fw_uri" ]]; then
    if ! grep -q "fpga_plutosky_" "$app_dir/plutosky-sdr-ctl.bb"; then
      printf '\nSRC_URI:append = "%s"\n' "$fw_uri" >> "$app_dir/plutosky-sdr-ctl.bb"
    fi
  fi
}

step_config() {
  pln_setup
  [[ -d "$PROOT/project-spec" ]] || step_create

  if [[ ! -d "$META_ADI/.git" ]]; then
    zed_info "cloning Analog Devices meta-adi (branch 2022_R2)"
    git clone --depth 1 -b 2022_R2 https://github.com/analogdevicesinc/meta-adi.git "$META_ADI"
  fi

  prepare_compat_xsa
  zed_info "importing hardware description from $COMPAT_XSA_DIR"
  (cd "$PROOT" && petalinux-config --get-hw-description="$COMPAT_XSA_DIR" --silentconfig </dev/null)

  stage_user_layer_files

  # Non-interactive PetaLinux top-level configuration (meta-adi + UART1 + sstate mirror + u-boot env)
  local cfg="$PROOT/project-spec/configs/config"
  python3 - "$cfg" "$META_ADI" <<'PY'
import re, sys
cfg_path, meta_adi = sys.argv[1], sys.argv[2]
txt = open(cfg_path, 'r').read()

def set_kv(key, val):
    global txt
    pat_set = re.compile(rf'^{re.escape(key)}=.*$', re.M)
    pat_unset = re.compile(rf'^# {re.escape(key)} is not set$', re.M)
    line = f'{key}={val}'
    if pat_set.search(txt):
        txt = pat_set.sub(line, txt)
    elif pat_unset.search(txt):
        txt = pat_unset.sub(line, txt)
    else:
        txt += f'\n{line}\n'

set_kv('CONFIG_USER_LAYER_0', f'"{meta_adi}/meta-adi-core"')
set_kv('CONFIG_USER_LAYER_1', f'"{meta_adi}/meta-adi-xilinx"')
set_kv('CONFIG_YOCTO_NETWORK_SSTATE_FEEDS', 'y')
set_kv('CONFIG_YOCTO_NETWORK_SSTATE_FEEDS_URL', '"https://edf.amd.com/sswreleases/rel-v2022/arm/sstate-cache"')
set_kv('CONFIG_SUBSYSTEM_SERIAL_PS7_UART_1_SELECT', 'y')
set_kv('CONFIG_SUBSYSTEM_SERIAL_PS7_UART_0_SELECT', 'n')
set_kv('CONFIG_SUBSYSTEM_MEMORY_PS7_DDR_0_BANKLESS_SIZE', '0x40000000')
set_kv('CONFIG_SUBSYSTEM_HOSTNAME', '"plutosky-7020"')
set_kv('CONFIG_SUBSYSTEM_PRODUCT', '"plutosky-7020"')
open(cfg_path, 'w').write(txt)
PY

  local bspconf="$PROOT/project-spec/meta-user/conf/petalinuxbsp.conf"
  cat > "$bspconf" <<EOF
# PlutoSky 7020 PetaLinux / Yocto BSP overrides
KERNEL_DTB = "zynq-plutosky-7020"
KERNEL_DTB_PATH = "\${WORKDIR}"

BB_NUMBER_THREADS = "6"
PARALLEL_MAKE = "-j 6"

# Remove ZU11EG-only fan daemon pulled by meta-adi petalinux-image-minimal.bbappend
IMAGE_INSTALL:remove = "adrv9009-zu11eg-fan-control"

# Full FW -> PL -> Kernel -> RF Frontend userspace toolkit
IMAGE_INSTALL:append = " plutosky-sdr-ctl openssh-sftp-server ethtool i2c-tools mtd-utils util-linux"
IMAGE_FEATURES:append = " debug-tweaks"
IMAGE_FSTYPES:append = " cpio.gz.u-boot tar.gz"

# Match ADI 2022_R2 meta-adi core layer compatibility cleanly
LAYERSERIES_COMPAT_adi-core = "rocko sumo thud warrior zeus dunfell gatesgarth honister"
EOF

  zed_info "applying silentconfig with meta-adi user layers"
  (cd "$PROOT" && petalinux-config --silentconfig </dev/null)

  # Inspect generated pl.dtsi so pl-delete-nodes matches exact DTG labels if needed
  local pldtsi="$PROOT/components/plnx_workspace/device-tree/device-tree/pl.dtsi"
  if [[ -f "$pldtsi" ]]; then
    zed_info "DTG pl.dtsi generated ($(wc -l < "$pldtsi") lines)"
  fi
}

step_component() {
  local comp=$1
  pln_setup
  [[ -d "$PROOT/project-spec" ]] || zed_die "project missing; run create + config first"
  stage_user_layer_files
  zed_info "petalinux-build -c $comp"
  (cd "$PROOT" && petalinux-build -c "$comp")
}

step_build() {
  pln_setup
  [[ -d "$PROOT/project-spec" ]] || zed_die "project missing; run create + config first"
  stage_user_layer_files
  zed_info "petalinux-build (full image: FSBL + U-Boot + DTB + ADI 5.15 Kernel + Yocto Rootfs)"
  (cd "$PROOT" && petalinux-build)
}

package_profile_bootbin() {
  local prof=$1
  local out_bin=$2
  local bit="$PROOT/images/linux/system.bit"
  if [[ "$prof" != "$PROFILE" ]]; then
    local prof_xsa="$ROOT/output/fpga-platform/plutosky_7020-$prof/plutosky_7020.sdk/system_top.xsa"
    [[ -f "$prof_xsa" ]] || return 0
    bit="$WORK/tmp_${prof}.bit"
    unzip -p "$prof_xsa" system_top.bit > "$bit"
  fi
  (cd "$PROOT" && petalinux-package --boot \
    --fsbl images/linux/zynq_fsbl.elf \
    --fpga "$bit" \
    --u-boot images/linux/u-boot.elf \
    --output "$out_bin" \
    --force)
  [[ "$prof" != "$PROFILE" ]] && rm -f "$bit" || true
  zed_info "packaged $out_bin"
}

step_package() {
  pln_setup
  package_profile_bootbin "$PROFILE" "$PROOT/images/linux/BOOT.BIN"
}

step_all_bootbins() {
  pln_setup
  mkdir -p "$OUT_DIR"
  package_profile_bootbin "$PROFILE" "$PROOT/images/linux/BOOT.BIN"
  local p
  for p in ofdm_trx_siso ofdm_rx_mimo ofdm_phy dfe_rf_v21 bypass; do
    if [[ -f "$ROOT/output/fpga-platform/plutosky_7020-$p/plutosky_7020.sdk/system_top.xsa" ]]; then
      package_profile_bootbin "$p" "$OUT_DIR/BOOT-${p}.BIN"
    fi
  done
}

step_stage() {
  pln_setup
  mkdir -p "$OUT_DIR"
  local imgs="$PROOT/images/linux"
  local f
  for f in BOOT.BIN image.ub boot.scr system.dtb uImage zImage zynq_fsbl.elf u-boot.elf rootfs.tar.gz rootfs.cpio.gz; do
    if [[ -f "$imgs/$f" ]]; then
      cp -f "$imgs/$f" "$OUT_DIR/$f"
    fi
  done
  if [[ -f "$imgs/rootfs.cpio.gz.u-boot" ]]; then
    cp -f "$imgs/rootfs.cpio.gz.u-boot" "$OUT_DIR/uramdisk.image.gz"
  fi
  if [[ -f "$imgs/system.dtb" ]]; then
    cp -f "$imgs/system.dtb" "$OUT_DIR/devicetree.dtb"
  fi
  cp -f "$ROOT/$BSP_SRC_REL/boot/uEnv.txt" "$OUT_DIR/uEnv.txt"
  cp -f "$ROOT/$BSP_SRC_REL/boot/plutosky.env.example" "$OUT_DIR/plutosky.env.example"
  zed_info "staged PlutoSky 7020 BSP outputs in $OUT_DIR"
}

case "$STEP" in
  create) step_create ;;
  config) step_config ;;
  fsbl) step_component bootloader ;;
  uboot) step_component u-boot ;;
  devicetree) step_component device-tree ;;
  kernel) step_component kernel ;;
  rootfs) step_component rootfs ;;
  build) step_build ;;
  package) step_package ;;
  all-bootbins) step_all_bootbins ;;
  stage) step_stage ;;
  all)
    step_create
    step_config
    step_build
    step_all_bootbins
    step_stage
    ;;
esac
