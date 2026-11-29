# PlutoSky factory backup manifest — 2026-11-27

Board: PlutoSky (vendor PlutoSDR-v0.38-compatible firmware), 192.168.5.200
Method: `dd` over ssh, gzip -1, integrity-verified byte counts.

| File | Source device | Raw bytes | Content |
|---|---|---|---|
| `mmcblk0p1-dd.gz` | /dev/mmcblk0p1 | 125,812,736 (exact partition size) | Full SD FAT boot partition — BOOT.BIN, FIT image, uEnv etc. Valid MSDOS5.0 boot sector verified |
| `mtdblock0.gz` | /dev/mtdblock0 | 1,048,576 (exact) | QSPI boot chain: FSBL+u-boot (XNLX boot header confirmed) |
| `mtdblock1.gz` | /dev/mtdblock1 | 131,072 (exact) | u-boot environment — **contains vendor refclk/model/1r1t logic, valuable for OS porting** |
| `mtdblock2.gz` | /dev/mtdblock2 | 917,504 (exact) | QSPI partition 2 (spare/backup image area) |
| `mtdblock3.gz` | /dev/mtdblock3 | 14,680,064 (exact) | QSPI Linux FIT image partition |

Checksums: `SHA256SUMS`. Restore procedures: `docs/plutosky/firmware-and-boot.md`
(SD: write image back to card; QSPI: flashcp/mtd write — only if ever needed).

## 2026-06-10 addition — board-2 SD backup

`mmcblk0p1-board2-dd.gz` — SD boot partition of the SECOND PlutoSky board
(host ip 192.168.5.201 at time of backup). Verified: decompressed size exactly
125,812,736 bytes. Content is byte-identical to board-1 backup except the FAT
volume serial number (cosmetic, set at format time): uEnv.txt, devicetree.dtb,
BOOT.bin, uImage all identical. Conclusion: both SD cards are factory clones;
either backup restores either board.

Deployment decision (user): openwifi will be flashed onto SD cards, NOT QSPI.
QSPI stays factory everywhere. The openwifi build produces
openwifi-plutosky_r2-sdcard.img; note the upstream README warns the
buildroot SPL boot chain has never been booted on plutosky hardware —
fallback if it fails: keep vendor BOOT.BIN (proven) and swap only
kernel/devicetree/rootfs on the SD.
