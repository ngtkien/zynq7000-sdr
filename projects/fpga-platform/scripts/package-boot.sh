#!/usr/bin/env bash
# Package build artifacts into bootable/loadable formats.
#   bit.bin  — runtime FPGA-manager loading (/lib/firmware on target)
#   BOOT.BIN — SD boot image (needs FSBL; built via xsct when absent)
#
# Usage: package-boot.sh <build-dir> <out-dir>
# Example: package-boot.sh output/fpga-platform/plutosky_7020-bypass releases/plutosky_7020-bypass
set -euo pipefail

BUILD=${1:?build dir containing system_top.bit and .sdk/system_top.xsa}
OUT=${2:?output dir}
mkdir -p "$OUT"

BIT=$BUILD/plutosky_7020.runs/impl_1/system_top.bit
[ -f "$BIT" ] || BIT=$(find "$BUILD" -name 'system_top.bit' | head -1)
XSA=$(find "$BUILD" -maxdepth 2 -name 'system_top.xsa' | head -1)
[ -f "$BIT" ] || { echo "no bitstream found in $BUILD"; exit 1; }

# 1) bit -> bit.bin: Zynq-7000 FPGA manager needs 32-bit word byte-swap.
python3 - "$BIT" "$OUT/system_top.bit.bin" <<'PY'
import sys, struct
src, dst = sys.argv[1], sys.argv[2]
data = open(src, 'rb').read()
# skip the .bit header: everything before the sync word 0xAA995566 (byte order of the .bit container)
sync = data.find(b'\xaa\x99\x55\x66')
if sync < 0:
    sys.exit("sync word not found — not a valid .bit file")
payload = data[sync:]
pad = (-len(payload)) % 4
payload += b'\x00' * pad
out = bytearray()
for i in range(0, len(payload), 4):
    out += payload[i:i+4][::-1]
open(dst, 'wb').write(bytes(out))
print(f"bit.bin written: {dst} ({len(out)} bytes)")
PY

# 2) BOOT.BIN via bootgen when FSBL is available.
FSBL=$(find "$BUILD" -name 'fsbl.elf' -o -name 'fsbl*executable*' 2>/dev/null | head -1)
if [ -z "$FSBL" ]; then
  echo "NOTE: no FSBL in build dir — generating with xsct (first time takes a few minutes)"
  export PATH=/opt/Xilinx/2026.1/Vitis/bin:/opt/Xilinx/2026.1/Vivado/bin:$PATH
  xsct -eval "
    set hw [openhw $XSA]
    # create platform + fsbl app using vitis classic flow
    platform create -name pfsbl -hw $XSA -proc ps7_cortexa9_0 -os standalone -out $BUILD/fsblws
    platform generate
    app create -name fsbl -platform pfsbl -template {Zynq FSBL} -lang c -proc ps7_cortexa9_0
    app build fsbl
  " >"$OUT/fsbl-build.log" 2>&1 && echo "fsbl built" || { echo "FSBL build failed — see $OUT/fsbl-build.log"; exit 1; }
  FSBL=$(find "$BUILD/fsblws" -name 'fsbl.elf' | head -1)
fi

cat > "$OUT/boot.bif" <<BIF
image : {
  [bootloader] $FSBL
  $BIT
  $OUT/u-boot.elf
}
BIF
if [ -f "$OUT/u-boot.elf" ]; then
  bootgen -image "$OUT/boot.bif" -arch zynq -o "$OUT/BOOT.BIN" -w && echo "BOOT.BIN written: $OUT/BOOT.BIN"
else
  echo "NOTE: u-boot.elf not present in $OUT — skipping BOOT.BIN."
  echo "      Vendor u-boot or the linux-bsp build provides it; bit.bin above is ready regardless."
fi
echo "== packaging complete"
