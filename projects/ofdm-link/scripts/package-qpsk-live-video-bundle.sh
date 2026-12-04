#!/usr/bin/env bash
# Assemble a full deliverable under repo output/:
#   board firmware (SD flash image + extracted BOOT/kernel/rootfs/dtb),
#   host GNU Radio live-video app, and standalone docs.
#
# Destination is gitignored (/output/). Does NOT include openwifi (clg484) builds.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"          # projects/ofdm-link
REPO="$(cd "$ROOT/../.." && pwd)"                # zynq7000-sdr
STAMP="$(date +%Y%m%d)"
NAME="plutosky-qpsk-live-video-demo-${STAMP}"
OUT="$REPO/output/$NAME"
BACKUP="$ROOT/results/plutosky-factory-backup"
FACTORY_BOOT="$ROOT/legacy/plutosky-factory-boot"

die() { echo "ERROR: $*" >&2; exit 1; }

[[ -f "$BACKUP/mmcblk0p1-dd.gz" ]] || die "missing $BACKUP/mmcblk0p1-dd.gz — run/restore factory backup first"
command -v mcopy >/dev/null || die "mcopy (mtools) required to extract FAT boot files"
command -v sha256sum >/dev/null || die "sha256sum required"

echo "==> staging $OUT"
rm -rf "$OUT"
mkdir -p \
  "$OUT/docs" \
  "$OUT/host" \
  "$OUT/board/vendor-firmware-v0.38/sdcard/fat-files" \
  "$OUT/board/vendor-firmware-v0.38/sdcard/partition-image" \
  "$OUT/board/vendor-firmware-v0.38/fpga" \
  "$OUT/board/vendor-firmware-v0.38/linux" \
  "$OUT/board/vendor-firmware-v0.38/qspi-factory-backup"

# --- Host app (reuse live-video kit packager into a temp tree, then move) ---
echo "==> host GNU Radio app"
"$ROOT/scripts/package-qpsk-live-video-host.sh" >/tmp/pkg-live-video-host.log
HOST_STAGE="$ROOT/dist/ofdm-link-live-video-${STAMP}"
[[ -d "$HOST_STAGE" ]] || die "host stage missing: $HOST_STAGE"
cp -a "$HOST_STAGE"/. "$OUT/host/"

# --- Board: full SD partition image (dd restore) ---
echo "==> SD partition image"
cp -a "$BACKUP/mmcblk0p1-dd.gz" \
  "$OUT/board/vendor-firmware-v0.38/sdcard/partition-image/mmcblk0p1.img.gz"
cp -a "$BACKUP/SHA256SUMS" \
  "$OUT/board/vendor-firmware-v0.38/sdcard/partition-image/SOURCE-SHA256SUMS"
cp -a "$BACKUP/MANIFEST.md" \
  "$OUT/board/vendor-firmware-v0.38/sdcard/partition-image/SOURCE-MANIFEST.md"

# --- Board: extract FAT files (BOOT / kernel / rootfs / dtb / uEnv) ---
echo "==> extract FAT boot files from SD image"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
gunzip -c "$BACKUP/mmcblk0p1-dd.gz" >"$TMP/mmc.img"
mcopy -i "$TMP/mmc.img" \
  ::BOOT.bin ::devicetree.dtb ::uEnv.txt ::uImage ::uramdisk.image.gz \
  "$TMP/"
FAT="$OUT/board/vendor-firmware-v0.38/sdcard/fat-files"
cp -a "$TMP/BOOT.bin" "$FAT/BOOT.bin"
cp -a "$TMP/devicetree.dtb" "$FAT/devicetree.dtb"
cp -a "$TMP/uEnv.txt" "$FAT/uEnv.txt"
cp -a "$TMP/uImage" "$FAT/uImage"
cp -a "$TMP/uramdisk.image.gz" "$FAT/uramdisk.image.gz"

# Convenience views (same bytes; docs tell you which folder to use)
cp -a "$FAT/BOOT.bin" "$OUT/board/vendor-firmware-v0.38/fpga/BOOT.bin"
cp -a "$FAT/uImage" "$OUT/board/vendor-firmware-v0.38/linux/uImage"
cp -a "$FAT/uramdisk.image.gz" "$OUT/board/vendor-firmware-v0.38/linux/uramdisk.image.gz"
cp -a "$FAT/devicetree.dtb" "$OUT/board/vendor-firmware-v0.38/linux/devicetree.dtb"
if [[ -f "$FACTORY_BOOT/plutosky-factory.dts" ]]; then
  cp -a "$FACTORY_BOOT/plutosky-factory.dts" \
    "$OUT/board/vendor-firmware-v0.38/linux/plutosky-factory.dts"
fi
if [[ -f "$FACTORY_BOOT/uEnv.txt" ]]; then
  cp -a "$FACTORY_BOOT/uEnv.txt" \
    "$OUT/board/vendor-firmware-v0.38/linux/uEnv.txt.reference"
fi

# --- QSPI factory backup (restore-only; demo keeps QSPI untouched) ---
echo "==> QSPI factory backup"
for f in mtdblock0.gz mtdblock1.gz mtdblock2.gz mtdblock3.gz; do
  [[ -f "$BACKUP/$f" ]] || die "missing $BACKUP/$f"
  cp -a "$BACKUP/$f" "$OUT/board/vendor-firmware-v0.38/qspi-factory-backup/"
done
cp -a "$BACKUP/MANIFEST.md" "$OUT/board/vendor-firmware-v0.38/qspi-factory-backup/"
cp -a "$BACKUP/SHA256SUMS" "$OUT/board/vendor-firmware-v0.38/qspi-factory-backup/"

# --- Docs ---
echo "==> docs"
cp -a "$ROOT/rf-demos/qpsk-live-video/DEMO-KIT.md" "$OUT/docs/00-DEMO-KIT.md"
cp -a "$ROOT/docs/live-video-streaming-demo.md" "$OUT/docs/01-OPERATOR.md"
cp -a "$ROOT/docs/live-video-datapath.md" "$OUT/docs/02-DATAPATH.md"
# 03-FLASH.md is generated below
cp -a "$REPO/docs/plutosky/firmware-and-boot.md" "$OUT/docs/04-FIRMWARE-AND-BOOT-REFERENCE.md"
cp -a "$REPO/docs/plutosky/hardware.md" "$OUT/docs/05-HARDWARE.md"
cp -a "$ROOT/reports/rf-demos/live-video-qpsk.md" "$OUT/docs/06-M-D1-METRICS.md"
cp -a "$ROOT/reports/rf-demos/live-video-mp4-split-pc.md" "$OUT/docs/07-M-D1b-SPLIT-PC.md"
cp -a "$ROOT/reports/hardware-openwifi/plutosky-factory-backup.md" "$OUT/docs/08-M-BACKUP.md"
cp -a "$ROOT/reports/rf-demos/live-video-qpsk-e2e-report.md" \
  "$OUT/docs/09-E2E-TECHNICAL-REPORT.md"

# --- Evidence samples (RF accepted + optional fresh + offline) ---
echo "==> evidence samples"
EVI="$OUT/evidence"
mkdir -p "$EVI/rf-accepted-2026-11-27/frames" "$EVI/offline-samples"
RES="$ROOT/results/gnuradio-live-video-2026-11-27"
OFFLINE="$ROOT/results/delivery-samples-20261130"

# Accepted RF run (primary sample for recipients)
for f in \
  bitrate1024-fps8-credit4-summary.json \
  bitrate1024-fps8-credit4-tx-metrics.jsonl \
  bitrate1024-fps8-credit4-rx-metrics.jsonl \
  bitrate1024-fps8-credit4-tx.log \
  bitrate1024-fps8-credit4-rx.log \
  bitrate1024-fps8-credit4-rep2-summary.json \
  delivery-metrics-refresh.json
do
  [[ -f "$RES/$f" ]] && cp -a "$RES/$f" "$EVI/rf-accepted-2026-11-27/"
done
if [[ -d "$RES/bitrate1024-fps8-credit4-frames" ]]; then
  cp -a "$RES/bitrate1024-fps8-credit4-frames/." "$EVI/rf-accepted-2026-11-27/frames/"
fi

# Fresh capture from capture-and-package script (if present)
CAPTURED_RUN="${CAPTURED_RUN:-}"
if [[ -n "$CAPTURED_RUN" && -f "$RES/${CAPTURED_RUN}-summary.json" ]]; then
  mkdir -p "$EVI/rf-fresh-${STAMP}"
  for f in summary.json tx-metrics.jsonl rx-metrics.jsonl tx.log rx.log analyzed.json; do
    src="$RES/${CAPTURED_RUN}-${f}"
    [[ -f "$src" ]] && cp -a "$src" "$EVI/rf-fresh-${STAMP}/"
  done
  [[ -d "$RES/${CAPTURED_RUN}-frames" ]] && \
    mkdir -p "$EVI/rf-fresh-${STAMP}/frames" && \
    cp -a "$RES/${CAPTURED_RUN}-frames/." "$EVI/rf-fresh-${STAMP}/frames/"
fi

# Offline synthetic JPEG + wire blob (always useful without RF)
if [[ -d "$OFFLINE" ]]; then
  cp -a "$OFFLINE/." "$EVI/offline-samples/"
fi

cat >"$EVI/README.md" <<EOF
# Evidence samples

| Path | What |
|---|---|
| \`rf-accepted-2026-11-27/\` | Closed M-D1-GR bench run @ 1.024 Mbit/s, 8 fps, credit 4096 — logs, JSONL, TX/RX JPEG dumps |
| \`delivery-metrics-refresh.json\` (inside rf-accepted) | Re-analyzed fps/latency summary |
| \`rf-fresh-*/\` | Optional new OTA capture from \`capture-and-package-qpsk-video.sh\` |
| \`offline-samples/\` | Synthetic test-pattern JPEGs + example Version-1 wire blob (no RF required) |

Accepted-run headline numbers (re-analyzed):

- delivery **100%** / **98.1%** (two 30 s runs)
- fps **7.987** / **7.837**
- latency median **161.4** / **164.5** ms
EOF

# Board identity note
cat >"$OUT/board/vendor-firmware-v0.38/README.md" <<'EOF'
# Board firmware — vendor PlutoSDR-compatible **v0.38**

| Item | Value |
|---|---|
| Product | PlutoSky **7020** (original) |
| SoC | Xilinx Zynq-7020 `XC7Z020` package **clg400** |
| RF | AD9361 |
| Board OS | Vendor Linux (Pluto-style) **v0.38** |
| FPGA | Vendor bitstream **inside `BOOT.bin`** (FSBL + bitstream + U-Boot) |
| Demo use | libiio I/Q front-end only — **no** openwifi on these boards |

## Layout

| Path | Contents |
|---|---|
| `sdcard/fat-files/` | Copy these 5 files onto a FAT32 microSD (easiest flash) |
| `sdcard/partition-image/mmcblk0p1.img.gz` | Full ~120 MiB partition for `dd` restore |
| `fpga/BOOT.bin` | Same as `sdcard/fat-files/BOOT.bin` — **the FPGA image is embedded here** (no separate `.bit` in the vendor SD layout) |
| `linux/` | `uImage` (kernel), `uramdisk.image.gz` (rootfs), `devicetree.dtb`, optional `.dts` |
| `qspi-factory-backup/` | Factory QSPI dumps — **do not flash for the demo**; keep QSPI factory |

## NOT included (on purpose)

- openwifi `plutosky_r2` bitstream / Buildroot image — targets **clg484**, wrong pinout for these **clg400** boards.
- Custom PetaLinux / Kuiper images — unused by this QPSK live-video demo.

See package root `docs/03-FLASH.md`.
EOF

# Flash guide (demo-specific, short)
cat >"$OUT/docs/03-FLASH.md" <<'EOF'
# Flash / boot the PlutoSky boards for this demo

Goal: both boards run **vendor firmware v0.38** so GNU Radio on the hosts can
stream I/Q over libiio. **Leave QSPI factory.** Prefer SD boot.

## Option A — FAT file copy (recommended)

1. Format a microSD as **FAT32**.
2. Copy **all five** files from `board/vendor-firmware-v0.38/sdcard/fat-files/`:
   - `BOOT.bin` — FSBL + **FPGA bitstream** + U-Boot
   - `uImage` — Linux kernel
   - `uramdisk.image.gz` — ramdisk rootfs
   - `devicetree.dtb`
   - `uEnv.txt`
3. Set the board **BOOT switch → SD**, insert card, power on.
4. Serial login: `root` / `analog`. Confirm IIO: `iio_info` on the host with `ip:<board>`.

## Option B — `dd` the whole partition

```bash
gunzip -c board/vendor-firmware-v0.38/sdcard/partition-image/mmcblk0p1.img.gz \
  | sudo dd of=/dev/sdX1 bs=4M status=progress conv=fsync
```

Replace `sdX1` with the card’s first partition. Double-check the device node.

## FPGA file

There is **no standalone `.bit`** in the vendor SD image. The programmable
logic bitstream is packaged inside `BOOT.bin` (Zynq bootgen image, `XNLX`
header). For this demo you flash/boot `BOOT.bin`; you do not Vivado-program a
loose bitstream.

Copy also mirrored at `board/vendor-firmware-v0.38/fpga/BOOT.bin`.

## QSPI

`board/vendor-firmware-v0.38/qspi-factory-backup/` is for **disaster restore
only**. The live-video demo does not require rewriting QSPI. See
`04-FIRMWARE-AND-BOOT-REFERENCE.md` if you ever need JTAG/DFU recovery.

## After boot — bench IPs

IPs are not persistent. Over serial (`/dev/serial/by-path/…`):

```sh
ip addr add 192.168.5.201/24 dev eth0   # TX board
ip addr add 192.168.5.200/24 dev eth0   # RX board
```

Then run the host app (`../host/README.md`): RX first, then TX.
EOF

# Top-level README
cat >"$OUT/README.md" <<EOF
# PlutoSky QPSK live-video demo — full output package

**Built:** ${STAMP}  
**Board firmware:** vendor **v0.38** (clg400 / AD9361)  
**Host app:** GNU Radio differential QPSK + JPEG video  
**Not:** openwifi / 802.11

This directory is a **self-contained deliverable**. Copy it anywhere; you do
not need the rest of the monorepo to flash boards or run the demo.

## Contents

| Path | What |
|---|---|
| \`docs/00-DEMO-KIT.md\` | **Start here** — which OS / FPGA / who runs DSP |
| \`docs/01-OPERATOR.md\` | How to run (Mac RX + Linux TX, 30 s MP4) |
| \`docs/02-DATAPATH.md\` | TX → framing → QPSK → RF → RX processing |
| \`docs/03-FLASH.md\` | How to flash SD / what \`BOOT.bin\` contains |
| \`docs/09-E2E-TECHNICAL-REPORT.md\` | Full end-to-end technical report (English) |
| \`board/vendor-firmware-v0.38/\` | SD image, FAT boot files, kernel, rootfs, QSPI backup |
| \`host/\` | Portable GNU Radio TX/RX + sample MP4 + launchers |
| \`evidence/\` | RF metrics + JPEG frame dumps + offline wire samples |
| \`SENDME.md\` | What to send / how recipients use this package |

## Quick path

1. Flash both boards per \`docs/03-FLASH.md\` (vendor v0.38 on SD).
2. Set bench IPs (.201 TX, .200 RX).
3. On RX PC: \`cd host && ./run-rx.sh --rx-uri ip:192.168.5.200\`
4. On TX PC: \`cd host && ./run-tx.sh --duration 30\`

## Platform map

| Layer | Component |
|---|---|
| TX host OS | Linux + GNU Radio 3.10 + ffmpeg + PyQt5 |
| RX host OS | macOS or Linux + GNU Radio 3.10 + PyQt5 |
| Board SoC | Zynq-7020 **clg400** |
| Board OS | Vendor Linux **v0.38** (\`uImage\` + \`uramdisk.image.gz\`) |
| FPGA | Vendor bitstream **inside** \`BOOT.bin\` |
| RF | AD9361 @ 2.45 GHz, 1.024 Mbit/s differential QPSK |

## Checksums

See \`SHA256SUMS\` in this directory (generated at pack time).
EOF

# Recipient-facing send note
cat >"$OUT/SENDME.md" <<EOF
# Package for sending

**Archive:** \`plutosky-qpsk-live-video-demo-${STAMP}.tar.gz\`  
**Built:** ${STAMP}

## What this zip contains

1. **board/** — vendor firmware v0.38 to flash microSD (\`BOOT.bin\` includes FPGA).
2. **host/** — GNU Radio TX/RX app + \`sample.mp4\` + \`run-tx.sh\` / \`run-rx.sh\`.
3. **docs/** — operator guide, datapath, flash, E2E technical report (English).
4. **evidence/** — measured RF samples (fps/latency/JPEG dumps) + offline framing samples.

## Recipient minimum path

\`\`\`bash
tar -xzf plutosky-qpsk-live-video-demo-${STAMP}.tar.gz
cd plutosky-qpsk-live-video-demo-${STAMP}
# flash SD from board/vendor-firmware-v0.38/sdcard/fat-files/  (see docs/03-FLASH.md)
cd host && ./check-deps.sh
# RX first, then TX
./run-rx.sh --rx-uri ip:192.168.5.200
./run-tx.sh --duration 30 --tx-uri ip:192.168.5.201
\`\`\`

## Evidence highlights

See \`evidence/README.md\`. Accepted bench: ~8 fps, ~161 ms median latency, ≥98% frame delivery.
EOF

# Board tree README pointer
cat >"$OUT/board/README.md" <<'EOF'
# Board artifacts

Only **vendor firmware v0.38** for PlutoSky 7020 (**clg400**) is shipped.

Open the folder `vendor-firmware-v0.38/README.md`, then flash with
`../docs/03-FLASH.md`.
EOF

echo "==> checksums"
(
  cd "$OUT"
  find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS
)

echo "==> tarball"
tar -C "$REPO/output" -czf "$REPO/output/${NAME}.tar.gz" "$NAME"

echo
echo "Wrote:"
echo "  $OUT"
echo "  $REPO/output/${NAME}.tar.gz"
du -sh "$OUT" "$REPO/output/${NAME}.tar.gz"
echo
echo "Top-level:"
find "$OUT" -maxdepth 3 -type d | sort | sed "s|^$REPO/||"
