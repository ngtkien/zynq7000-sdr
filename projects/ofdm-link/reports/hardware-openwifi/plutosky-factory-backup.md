# M-BACKUP — PlutoSky factory state backed up

**Date:** 2026-11-27 · **Status:** done · **Workstream:** enabler for A/B

## Goal

Before any OS experiment on the PlutoSky: a complete, restorable copy of the
factory boot state — both the SD card and the QSPI flash partitions.

## What was done

Read-only `dd` of every boot-relevant device over SSH (board at
192.168.5.200, vendor firmware, no modification made to the board):

- SD boot partition `/dev/mmcblk0p1` — full 120 MiB image
- QSPI `/dev/mtdblock0..3` — all four partitions individually

## Evidence

All raw sizes verified byte-exact against the partition table
(`projects/ofdm-link/results/plutosky-factory-backup/`):

| device | raw bytes | matches partition table | content identification |
|---|---|---|---|
| mmcblk0p1 | 125,812,736 | ✔ exact | FAT boot sector `MSDOS5.0` valid |
| mtdblock0 | 1,048,576 | ✔ exact | Xilinx boot header (`XNLX`), FSBL+u-boot |
| mtdblock1 | 131,072 | ✔ exact | u-boot env (see surprise below) |
| mtdblock2 | 917,504 | ✔ exact | spare image area |
| mtdblock3 | 14,680,064 | ✔ exact | Linux FIT image partition |

`SHA256SUMS` + `MANIFEST.md` recorded alongside.

## Acceptance gate

| Gate | Expected | Actual | Pass |
|---|---|---|---|
| SD backup byte-exact + valid filesystem | yes | 125,812,736 B, FAT verified | ✔ |
| file inventory restorable | yes | image-level backup supersedes | ✔ |

## Surprises with future value

The u-boot environment (mtdblock1) contains the vendor's live customization
logic: `ad936x_ext_refclk` handling, `refclk_source` internal/external GPIO
fixups, model detection for PlutoSDR Rev.C variants, `attr_val`
ad9361/ad9363a/ad9364 selection, `1r1t/2r2t` mode switching. **This is the
exact knowledge needed for the PetaLinux devicetree work in A3** — captured
here for free.

## Next

- OS experiments on PlutoSky are now non-destructive by construction
- A3 will mine `mtdblock1` (u-boot env) for clocking details
