#!/bin/bash
# Build the ZedBoard boot images on <build-machine>.
# Kuiper: uImage, device tree, BOOT.BIN, modules.
# PetaLinux-style: BOOT.BIN + image.ub, kernel built with the AD9361 driver.
#
# Sources must already be at:
#   $BOARD_WORK/src/openwifi
#   $BOARD_WORK/src/zed_fmcs2/sdk/system_top.xsa
# The ADI kernel (CONFIG_AD9361=y) is prepared before either image is packed.
set -eu
export PATH="/usr/bin:/usr/local/bin:${PATH:-}"

ROOT=${BOARD_WORK:-"$HOME/zedboard-images"}
SRC=$ROOT/src/openwifi
XSA=$ROOT/src/zed_fmcs2/sdk/system_top.xsa
SHIM=$ROOT/shim
OUT_K=$ROOT/out/kuiper
OUT_P=$ROOT/out/petalinux
mkdir -p "$SHIM/Vitis/2022.2" "$OUT_K" "$OUT_P" "$ROOT/bin" "$ROOT/hosttools"

cat > "$SHIM/Vitis/2022.2/settings64.sh" << 'EOF'
source /opt/xilinx/2025.2/Vitis/settings64.sh
source /opt/xilinx/2025.2/Vivado/settings64.sh
EOF

export PATH="$ROOT/bin:$PATH"
export GIT_TERMINAL_PROMPT=0

if [[ ! -x "$ROOT/bin/mkimage" ]]; then
  echo "STAGE mkimage"
  rm -rf "$ROOT/hosttools/mkimage-rpm"
  mkdir -p "$ROOT/hosttools/mkimage-rpm"
  cd "$ROOT/hosttools/mkimage-rpm"
  dnf download uboot-tools
  rpm2cpio uboot-tools-*.rpm | cpio -idmu
  cp usr/bin/mkimage "$ROOT/bin/mkimage"
  chmod 755 "$ROOT/bin/mkimage"
fi

# shellcheck disable=SC1091
set +u
source "$SHIM/Vitis/2022.2/settings64.sh"
set -u

test -d "$SRC"
test -f "$XSA"
test -f "$SRC/kernel_boot/kernel_config"
grep -q '^CONFIG_AD9361=y' "$SRC/kernel_boot/kernel_config"
echo "STAGE kernel AD9361 enabled in kernel_config before compile"

KSRC=$SRC/adi-linux
if [[ ! -f "$KSRC/arch/arm/boot/uImage" ]] || ! grep -q '^CONFIG_AD9361=y' "$KSRC/.config" 2>/dev/null; then
  cd "$SRC/user_space"
  sed -i 's/make oldconfig/make olddefconfig/' ./prepare_kernel.sh
  ./prepare_kernel.sh "$SHIM" 32
else
  echo "STAGE kernel already built"
fi

grep -q '^CONFIG_AD9361=y' "$KSRC/.config"
test -f "$KSRC/drivers/iio/adc/ad9361.c"
test -f "$KSRC/arch/arm/boot/uImage"
echo "STAGE kernel AD9361 built in"

DTC=$KSRC/scripts/dtc/dtc
test -x "$DTC"
"$DTC" -I dts -O dtb -o "$OUT_K/devicetree.dtb" \
  "$SRC/kernel_boot/boards/zed_fmcs2/devicetree.dts"
cp -a "$KSRC/arch/arm/boot/uImage" "$OUT_K/uImage"
cp -a "$KSRC/arch/arm/boot/zImage" "$OUT_P/zImage"

if [[ -z "$(find "$OUT_K/modules" -name '*.ko' -print -quit 2>/dev/null)" ]]; then
  echo "STAGE openwifi modules"
  cd "$SRC/driver"
  ./make_all.sh "$SHIM" 32
  mkdir -p "$OUT_K/modules"
  find "$SRC/driver" "$KSRC" -name '*.ko' -exec cp -a {} "$OUT_K/modules/" \;
else
  echo "STAGE modules already built"
fi

if [[ ! -s "$OUT_K/BOOT.BIN" ]]; then
echo "STAGE BOOT.BIN"
xvfb=$(find /usr /opt -path '*/linux64/*' -name Xvfb -type f 2>/dev/null | head -1)
if [[ -n "$xvfb" ]]; then
  fontdir=$ROOT/hosttools/fonts/misc
  if [[ ! -f "$fontdir/6x13.pcf.gz" || ! -f "$fontdir/cursor.pcf.gz" ]]; then
    rm -rf "$ROOT/hosttools/fonts-rpm"
    mkdir -p "$ROOT/hosttools/fonts-rpm"
    cd "$ROOT/hosttools/fonts-rpm"
    dnf download xorg-x11-fonts-misc
    rpm2cpio xorg-x11-fonts-misc-*.rpm | cpio -idmu
    mkdir -p "$ROOT/hosttools/fonts"
    cp -a usr/share/X11/fonts/misc "$ROOT/hosttools/fonts/"
  fi
  printf '%s\n' 2 \
    '6x13.pcf.gz -misc-fixed-medium-r-semicondensed--13-120-75-75-c-60-iso8859-1' \
    'cursor.pcf.gz cursor' > "$fontdir/fonts.dir"
  mkdir -p "$ROOT/bin"
  # xsct passes its own -fp. The last -fp is the one Xvfb keeps.
  cat > "$ROOT/bin/Xvfb" << EOF
#!/bin/bash
exec "$xvfb" "\$@" -fp "$fontdir"
EOF
  chmod 755 "$ROOT/bin/Xvfb"
  export PATH="$ROOT/bin:$PATH"
fi
cd "$SRC/user_space"
./boot_bin_gen.sh "$SHIM" zed_fmcs2 "$XSA"
cp -a "$SRC/kernel_boot/boards/zed_fmcs2/output_boot_bin/BOOT.BIN" "$OUT_K/BOOT.BIN"
cp -a "$OUT_K/BOOT.BIN" "$OUT_P/BOOT.BIN"
if [[ -f "$SRC/user_space/system_top.bit.bin" ]]; then
  cp -a "$SRC/user_space/system_top.bit.bin" "$OUT_K/system_top.bit.bin"
fi
else
  echo "STAGE BOOT.BIN already built"
  cp -a "$OUT_K/BOOT.BIN" "$OUT_P/BOOT.BIN"
fi

echo "STAGE petalinux image.ub"
sed 's#root=/dev/mmcblk0p2 rw earlyprintk rootfstype=ext4 rootwait#earlyprintk root=/dev/ram0 rw#' \
  "$SRC/kernel_boot/boards/zed_fmcs2/devicetree.dts" > "$OUT_P/devicetree.dts"
"$DTC" -I dts -O dtb -o "$OUT_P/devicetree.dtb" "$OUT_P/devicetree.dts"

stage=$OUT_P/initramfs-root
rm -rf "$stage"
mkdir -p "$stage/bin" "$stage/proc" "$stage/sys" "$stage/dev"
curl -fL --retry 3 -o "$stage/bin/busybox" \
  "https://busybox.net/downloads/binaries/1.31.0-defconfig-multiarch-musl/busybox-armv7l"
chmod 755 "$stage/bin/busybox"
cat > "$stage/init" << 'EOF'
#!/bin/busybox sh
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
echo "ZedBoard image with AD9361 driver"
ls /sys/bus/iio/devices 2>/dev/null || true
exec /bin/sh
EOF
chmod 755 "$stage/init"
( cd "$stage" && find . | cpio -o -H newc ) | gzip -9 > "$OUT_P/initramfs.cpio.gz"

cat > "$OUT_P/image.its" << EOF
/dts-v1/;
/ {
    description = "ZedBoard AD9361";
    #address-cells = <1>;
    images {
        kernel {
            description = "Linux kernel";
            data = /incbin/("zImage");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x8000>;
            entry = <0x8000>;
            hash-1 { algo = "sha256"; };
        };
        fdt {
            description = "ZedBoard FMCOMMS device tree";
            data = /incbin/("devicetree.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-1 { algo = "sha256"; };
        };
        ramdisk {
            description = "initramfs";
            data = /incbin/("initramfs.cpio.gz");
            type = "ramdisk";
            arch = "arm";
            os = "linux";
            compression = "gzip";
            hash-1 { algo = "sha256"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            description = "boot";
            kernel = "kernel";
            fdt = "fdt";
            ramdisk = "ramdisk";
        };
    };
};
EOF

cd "$OUT_P"
mkimage -f image.its image.ub
cat > boot.cmd << 'EOF'
setenv bootargs console=ttyPS0,115200 earlycon root=/dev/ram0 rw
fatload mmc 0:1 0x10000000 image.ub
bootm 0x10000000
EOF
mkimage -A arm -O linux -T script -C none -n boot -d boot.cmd boot.scr

echo "STAGE done"
ls -lh "$OUT_K/uImage" "$OUT_K/BOOT.BIN" "$OUT_K/devicetree.dtb" "$OUT_P/image.ub" "$OUT_P/BOOT.BIN" "$OUT_P/boot.scr"
