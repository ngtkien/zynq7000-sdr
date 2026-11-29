# M-OS2 — hybrid FIT control experiment: openwifi Linux + vendor clg400 FPGA

**Date:** 2026-11-27 · **Status:** done · **Workstream:** A/OS

## Goal

Prove whether AD9361 SPI/control access works when the openwifi Linux kernel, device tree, and rootfs are booted with the vendor clg400 FPGA bitstream. A successful probe isolates the openwifi failure to the openwifi clg484 FPGA bitstream/pinout rather than the board, kernel, SPI controller, power, or radio clocking.

## What was done

- Board 2 SD partition 1 was mounted offline on the host.
- `hybrid.itb` was copied onto the SD card:
  - size: 19,510,040 bytes
  - md5: `5af87b837874f6e92799a7f082b82c0c`
  - sha256: `ef569088b2e04bc44a6ed8f38074d967158fdb5528960b371ee543b105d384a5`
- `uEnv.txt` was written offline and verified byte-for-byte against `results/sd-staging/uEnv.txt.hybrid`:
  - size: exactly 182 bytes
  - sha256: `f9fe6e6c6367070164e9eac737974b788fea01fc269a6d7d77b97ee5572eddeb`
  - content:
    ```
    bootargs=console=ttyPS0,115200 maxcpus=1 rootfstype=ramfs root=/dev/ram0 rw clk_ignore_unused
    uenvcmd=load mmc 0 ${fit_load_address} hybrid.itb && bootm ${fit_load_address}#config@0
    ```
- Board 2 was power-cycled. Serial was captured through the stable by-path console device.

## Evidence

Raw serial log: `projects/ofdm-link/results/hybrid-fit-2026-11-27/board2-serial.log`

Log sha256: `eee2ed10bab215f2fe5bced2e6c129ea4632be61c07eb145f01c1a825308319a`

Key facts from the log:

- U-Boot read the expected 182-byte `uEnv.txt` and then loaded the intended image:
  - `reading hybrid.itb`
  - `19510040 bytes read`
- The FIT image contained the openwifi kernel/rootfs/dtb plus the vendor FPGA image:
  - `Description: openwifi kernel`
  - `Description: openwifi rootfs`
  - `Description: openwifi dtb`
  - `Description: Vendor FPGA bitstream`
- The FPGA bitstream was the correct clg400 vendor bitstream and programmed successfully:
  - `part number = "7z020clg400"`
  - `Programming full bitstream... OK`
- The booted kernel was the openwifi kernel:
  - `Linux version 6.12.0-openwifi`
- The AD9361 probe succeeded:
  - `ad9361 spi0.0: ad9361_probe : enter (ad9361)`
  - `ad9361 spi0.0: ad9361_probe : AD936x Rev 0 successfully initialized`
- The ADI data converter blocks also probed:
  - `cf_axi_dds ... probed DDS AD9361`
  - `cf_axi_adc ... probed ADC AD9361 as MASTER`
- Userspace reached the openwifi login prompt:
  - `OpenWiFi Buildroot shared system`
  - `openwifi login:`

## Acceptance gate result

| Gate | Expected | Actual | Pass? |
|---|---|---|---|
| Hybrid FIT is loaded | U-Boot reads `hybrid.itb`, not `openwifi.itb` | `reading hybrid.itb`, 19,510,040 bytes | PASS |
| FPGA is vendor clg400 | bitstream part number is `7z020clg400` | exact match in FIT load log | PASS |
| FPGA programming | full bitstream programs successfully | `Programming full bitstream... OK` | PASS |
| AD9361 control path | `ad9361_probe` succeeds under openwifi Linux | `AD936x Rev 0 successfully initialized` | PASS |
| Openwifi userspace | boot reaches openwifi login | login prompt reached | PASS |

## Deviations / surprises

- Because board power and USB serial are carried together, the first attempted boot log was incomplete. A reconnecting by-path serial logger fixed this; the saved log contains the complete relevant second boot from U-Boot onward.
- `ad7291 ... failed with error -5`, the `mwipcore` messages, and the DHCP server failure are not relevant to this control experiment. The radio control path and IIO data converter blocks are the decisive evidence.
- This experiment does **not** mean openwifi is operational on the vendor FPGA. The vendor bitstream does not contain the openwifi TX/RX/openofdm datapath. The experiment only proves that the AD9361 control path works when the FPGA targets the correct clg400 pinout.

## Conclusion

The hybrid control experiment is positive: openwifi Linux can probe and initialize the AD9361 when paired with the vendor clg400 FPGA. This closes the remaining uncertainty in the root-cause analysis. The upstream openwifi failure on these boards is FPGA-bitstream/package-pinout specific, not a board hardware, kernel, SPI, power, or clocking fault.

## Next

- Pivot to the vendor-firmware GNU Radio path for M-D0/M-D1.
- Treat an openwifi clg400 hardware retarget as optional future work requiring a full openwifi-hw rebuild with the saved clg400 constraints.
