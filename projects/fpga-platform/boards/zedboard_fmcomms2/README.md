# ZedBoard + AD-FMCOMMS2/3 (`zedboard_fmcomms2`) Board Shell

Vivado `2026.1` / `hdl_2026_r1` FPGA platform target for **ZedBoard (`xc7z020clg484-1`) + AD-FMCOMMS2/3 (FMC LPC)**.

## Architecture & Compatibility

- **Identical User DSP Slot (`user_slot_0 @ 0x43C00000`):** Exposes the exact same register map and CSR interface as `plutosky_7020`, supporting all five profiles: `bypass`, `dfe_rf`, `ofdm_phy`, `ofdm_trx_siso`, and `ofdm_rx_mimo`.
- **Direct `l_clk` Datapath (No `util_wfifo` Stall):** Clocks `util_cpack2`, `util_upack2`, `axi_ad9361_adc_dma`, and `axi_ad9361_dac_dma` directly on `axi_ad9361/l_clk` (rather than `fmcomms2_bd.tcl`'s 8-sample `util_wfifo`), so short/arbitrary-length `0x07A5` gated OFDM bursts flush immediately to DDR.
- **Stock ADI Kuiper Compatibility:** Keeps `zed_system_bd.tcl` peripherals, `axi_sysid_0` (`[fmcomms2] on [zed]` + `fpga-platform:<profile>`), `axi_ad9361 @ 0x79020000`, `rx_dma @ 0x7C400000`, and `tx_dma @ 0x7C420000` at stock ADI addresses.
- **ZedBoard `-1` Silicon Timing:** Uses `4.000 ns` (`250 MHz`, up to `61.44 MSPS` 2R2T) on `bypass`/`dfe_rf`, and `5.000 ns` (`200 MHz`, up to `50.0 MSPS` 2R2T) via `system_constr_ofdm.xdc` on `ofdm_*` profiles.

## Hardware Checklist

- Seat **AD-FMCOMMS2/3** onto the ZedBoard **FMC LPC** connector **before power-on**.
- Verify **VADJ jumper `J18 = 2.5 V`** (`LVDS_25`).
- Default RF limits: bare AD9361 TX delivers ~`+7 dBm` max CW (no external `PGA-102+` PA); use `>= 20 dB` attenuation in cabled TX->RX loopback.

## Build & Runtime Load

```bash
# 1. Build missing ZedBoard ADI library IPs once
projects/fpga-platform/scripts/build-libs.sh zedboard_fmcomms2

# 2. Build a bitstream + .bit.bin + bitstream-meta.json (e.g., bypass or ofdm_trx_siso)
projects/fpga-platform/scripts/build.sh zedboard_fmcomms2 bypass

# 3. Runtime-load over SSH (verifies clg484 identity before flashing fpga0)
projects/fpga-platform/scripts/load-fpga.sh --ip 192.168.5.168 --board zedboard_fmcomms2 --profile bypass

# Optional: compile UIO overlay for /dev/uio0 access under ADI Kuiper Linux
dtc -@ -I dts -O dtb -o output/fpga-platform/zedboard_fmcomms2-user-slot.dtbo \
  projects/fpga-platform/boards/zedboard_fmcomms2/zynq-zed-fmcomms2-user-slot.dts
```

For full ZedBoard SD image flashing (kernel, modules, DTB, `BOOT.BIN`), use [`scripts/adi-kuiper-linux.sh`](../../../../scripts/adi-kuiper-linux.sh) and [`scripts/sdcard-setup.sh`](../../../../scripts/sdcard-setup.sh).
