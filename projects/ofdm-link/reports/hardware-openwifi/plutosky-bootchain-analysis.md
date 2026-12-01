# M-OS2 pre-analysis — PlutoSky boot chain and flashing options

Status: analysis complete ahead of build completion. No hardware action yet.

## Key facts (verified from factory backup + openwifi buildroot docs)

Factory vendor boot chain (both boards, QSPI untouched):
- QSPI `mtd0` (qspi-fsbl-uboot) holds FSBL+U-Boot; BootROM loads it from QSPI.
- Vendor U-Boot `sdboot` loads from SD FAT: `uImage` (kernel),
  `devicetree.dtb`, `uramdisk.image.gz` (u-boot-wrapped cpio.gz ramdisk),
  then `bootm`. Vendor `uEnv.txt` on SD can override env (`uenvcmd` hook).
- FPGA: vendor flow configures fabric from the bitstream inside BOOT.bin.

openwifi buildroot output (per buildroot/README.md):
- SD layout: p1 64 MiB FAT32 (BOOT.BIN=SPL, u-boot.img, uEnv.txt, uImage,
  devicetree.dtb, system_top.bit.bin), p2 96 MiB ext4 rootfs.
- BOOT.BIN here is U-Boot SPL, NOT the Xilinx FSBL composite — files are not
  interchangeable by name with the vendor scheme.
- U-Boot configures the FPGA from `system_top.bit.bin` before kernel boot.
- plutosky_r2 fragment also builds rootfs.cpio.gz (CPIO_FULL) for the QSPI/FIT
  packaging path.
- WARNING (upstream): the buildroot SPL boot chain never booted on plutosky
  hardware (antsdr targets were tested; plutosky was not).

## Flashing options for M-OS2

Option A — stock buildroot SD image (try first):
  dd openwifi-plutosky_r2-sdcard.img to SD. If SPL boots on real hardware,
  done. Risk: SPL untested on plutosky.

Option B — hybrid: factory boot chain + openwifi payload (fallback):
  Keep factory QSPI FSBL/U-Boot (already proven, untouched). Prepare SD FAT
  with: openwifi uImage + plutosky_r2 devicetree.dtb + uramdisk.image.gz
  (mkimage-wrapped buildroot rootfs.cpio.gz) + tailored uEnv.txt.
  Open question: FPGA bitstream. Vendor FSBL loads the VENDOR bitstream;
  openwifi needs its own fabric. Resolution path: openwifi runtime FPGA
  reload — user_space/wgd.sh has an "FPGA reload policy" (verify at flash
  time), i.e. reload fabric from Linux userspace via the Zynq devcfg/FPGA
  manager, then insmod openwifi driver. Verify wgd.sh mechanics before
  committing to this path.

Option C — repack vendor-style SD with openwifi kernel/rootfs only:
  vendor SD layout + openwifi uImage/dtb/ramdisk, still requires the same
  FPGA-reload answer as option B.

## Decision rule

Try A first (one dd, zero composition). If serial shows no SPL boot or hangs
before U-Boot, fall back to B. Serial console on /dev/ttyUSB* is the verdict
channel; factory SD+QSPI backups are preserved either way.

## Update 2026-06-10 — FPGA reload question RESOLVED

Verified in openwifi user_space: `wgd.sh` calls `load_fpga_img.sh`, which
reloads the FPGA fabric at runtime through the Linux FPGA manager
(`/sys/class/fpga_manager/fpga0/firmware`) using the openwifi
`system_top.bit.bin` shipped in the rootfs. Therefore the boot-time FPGA
content is irrelevant: even if the factory FSBL loads the vendor bitstream,
it is replaced before the openwifi driver loads. **Option B (hybrid boot) is
fully viable with zero boot-chain risk.**
