#!/bin/bash
# Open-source ZedBoard (Zynq-7020) SD image.
# Buildroot + U-Boot SPL + the public Xilinx GitHub kernel and U-Boot trees.
# Does not call Vivado, Vitis, PetaLinux, xsct, or bootgen.
set -eu

ROOT=${1:-"$HOME/zedboard-sd-image"}
JOBS=${JOBS:-8}
TAG=2025.02.9

mkdir -p "$ROOT"
cd "$ROOT"

if [[ ! -d buildroot/.git ]]; then
  git clone --depth 1 --branch "$TAG" https://github.com/buildroot/buildroot.git
fi

cd buildroot
make zynq_zed_defconfig

if ! grep -q 'BR2_TARGET_GENERIC_GETTY_PORT="ttyPS0"' .config; then
  cat >> .config << 'EOF'
BR2_TARGET_GENERIC_GETTY=y
BR2_TARGET_GENERIC_GETTY_PORT="ttyPS0"
EOF
  make olddefconfig
fi

make -j"$JOBS"

echo "SD image: $PWD/output/images/sdcard.img"
ls -lh output/images/sdcard.img output/images/boot.bin output/images/uImage output/images/system.dtb
