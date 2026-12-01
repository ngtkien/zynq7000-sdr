# M-OS2 root cause: boards are clg400 hardware, openwifi targets clg484

Status: **root cause proven** (2026-11-27). openwifi cannot run on these boards with the upstream bitstream.

## The boards are PlutoSky 7020 (original), not PlutoSky R2

Physical/firmware evidence:
- QSPI flash chip `w25q128` = **16 MiB** (R2 has 32 MB)
- Factory FPGA bitstream header: `7z020clg400`, build date 2025-12-16
- Vendor repo match: `OpenSourceSDRLab/PlutoSky_7020_AD936X_SDR` — specs literally "XC7Z020-CLG400, 1 GB DDR3, 16 MB QSPI"
- R2 (`OpenSourceSDRLab/PlutoSky-R2`) is the successor: XC7Z020-**CLG484**, 32 MB flash

## Proof chain (each step independently verified)

1. Vendor bitstream (clg400-targeted) fully operates AD9361 on this hardware: `ad9361_probe : AD936x Rev 0 successfully initialized` on board 1 control test — SPI/radio hardware is good.
2. openwifi-hw plutosky_r2 bitstream targets `xc7z020clg484-2`; its SPI constraints `spi_csn=V10 spi_clk=U12 spi_mosi=U10 spi_miso=U9` match the **R2 clg484 schematic exactly** (checked PlutoSky-R2_Schematic.pdf bank 13).
3. Xilinx package pinout tables (`xc7z020clg400pkg.txt` / `xc7z020clg484pkg.txt`): same pin names map to entirely different IO sites across the two packages. E.g. `U12` = IO_L2N_T0_**34** on clg400 vs IO_L5P_T0_13 on clg484; `U11` is **VCCO_13 (a power pin)** on clg400 vs RF_RESET IO on clg484. clg400 bonds only 29 bank-13 IOs vs 57 on clg484.
4. Therefore under the openwifi bitstream the SPI signals leave the FPGA on IO sites that are physically unconnected (or power pins) on the clg400 PCB: `PRODUCT_ID 0xFF`, no AD9361 clock, and any AXI read into the rf-clock domain (openofdm regs at 0x83c*) hangs the bus — explains both observed hard hangs.

## Correct clg400 pinout (extracted, saved)

`refs/plutosky-hw/plutosky-7020-clg400-pinout.xdc` — full 57-line constraints extracted from the vendor firmware patch `plutosky-7020-plutosdr-fw-v0.38.patch`. Key SPI pins: `spi_csn=R17, spi_clk=V18, spi_mosi=P16, spi_miso=V17` (LVCMOS25); `gpio_resetb=R19, enable=T15, txnrx=P18, gpio_en_agc=P20`. Full LVDS data interface + gpio_status/gpio_ctl included. Schematics (3 revisions) in `refs/plutosky-hw/`.

## Consequences

- QSPI DFU deployment impossible regardless: FIT 20.2 MiB > 14 MiB mtd3 (and flash is 16 MiB total). SD-boot hybrid path works mechanically — openwifi Linux boots fine, only the PL is wrong.
- openwifi on THESE boards requires a full openwifi-hw retarget to `xc7z020clg400` with the clg400 pinout (all banks, incl. RGMII/GMII ethernet: PHY pins live in bank 35 — see schematic), then timing closure in Vivado. Upstream cannot help: they never ran the board. Vendor could do it easily (they own both designs) — support@opensourcesdrlab.com.
- Meanwhile the vendor firmware fully works, and vendor GNU Radio demos `03_Two-PC-File-Transfer` / `04_Two-PC-Live-Camera` (saved in `refs/plutosky-hw/gnuradio-demos-r2/`) implement exactly the project goals M-D0/M-D1 over the working radio. **Decision 2026-11-27: pivot to GNU Radio link for the demo goals; openwifi clg400 rebuild is optional future work.**
- Vendor released official openwifi for R2/clg484 (`jtag_spi_openwifi.zip`, PlutoSky-R2 release v1.0.0, 2026-11-09) — confirms openwifi clg484 works on NEW boards, irrelevant for ours.

## Operational lessons (do not repeat)

- **Gather vendor repos/docs FIRST** before debugging silicon — the repos answer revision questions immediately.
- Never read openofdm PL registers while AD9361 clock is absent (AXI hang).
- Never run stock `wgd.sh` FPGA reload (PL-access-during-reload hang).
- `/dev/mmcblk0p1` auto-mounts ro at `/boot` under openwifi; dirty FAT after hard power-cycles → silent write loss. Remount rw or write SD offline.
- Serial ttyUSB numbers shift across power-cycles when logger processes hold nodes; use `/dev/serial/by-path/`.
- Host wifi is flaky for board transfers; ssh/scp -O outbound works when inbound is firewalled.
