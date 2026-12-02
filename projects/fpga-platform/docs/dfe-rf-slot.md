# User DSP slot — `dfe_rf` profile (`@0x43C00000`)

Reference for the `dfe_rf` profile implemented in `projects/fpga-platform/rtl/user_slot/`.
It extends the PlutoSky 7020 `bypass` shell with a runtime-controllable RF front-end
DSP slot spliced into AD9361 channel 0 on `l_clk`, controlled over AXI4-Lite at `0x43C00000`.

## Architecture

```
RX ch0: axi_ad9361/adc_{data,valid,enable}_{i0,q0}
          │
          ▼
     [ user_slot_0 ] ──> (bypass_d1 OR 1st-order shift IIR DC blocker) ──> rx_fir_decimator
                         + peak / clip / DC-est / sample-count telemetry

TX ch0: tx_fir_interpolator/data_out_{0,1}
          │
          ▼
     [ user_slot_0 ] ──> (bypass_d1 OR symmetric 16-bit signed clipper) ──> axi_ad9361/dac_data_{i0,q0}
                         + TX peak / clip / sample-count telemetry

Control: sys_ps7 M_AXI_GP0 @ 0x43C00000 (100 MHz, 4 KiB) <── closed-loop CDC ──> l_clk (up to 250 MHz)
```

Out of reset (`CTRL = 0x00000083`), both `RX_BYPASS` and `TX_BYPASS` are enabled so the
data plane is bit-exact with `bypass` until userspace explicitly turns DSP blocks on.

## Closed-loop CDC & AXI hang immunity

- Every AXI4-Lite read/write handshake runs exclusively on `s_axi_aclk` (`100 MHz`) and
  never waits for `l_clk`. Stopping `l_clk` at `0 Hz` never stalls Linux or `devmem`.
- Control writes update quasi-static holding registers and flip a toggle bit (`cfg_req_tog_reg`)
  synchronized by 2-FF `ASYNC_REG` stages into `l_clk`, latching all configuration fields
  atomically on one `l_clk` cycle.
- Telemetry uses a ping-pong toggle handshake (`snap_req_tog_reg` ↔ `snap_ack_tog_reg`). When
  `l_clk` is running, coherent snapshots stream continuously to `s_axi_aclk`; if `l_clk` stops,
  read registers cleanly hold their last valid snapshot.
- Exception rules live in [`rtl/user_slot/user_slot_cdc.xdc`](../rtl/user_slot/user_slot_cdc.xdc).

## Register map (`0x43C00000`, 4 KiB window)

| Offset | Name | Access | Reset | Description |
|---|---|---|---|---|
| `0x00` | `MAGIC_ID` | RO | `0x44464531` | ASCII `"DFE1"` |
| `0x04` | `VERSION` | RO | `0x00010001` | Major `0x0001`, profile `0x0001` (`dfe_rf`) |
| `0x08` | `SCRATCH` | RW | `0x00000000` | General-purpose 32-bit scratch register |
| `0x0C` | `CTRL` | RW | `0x00000083` | `[0]` `RX_BYPASS`, `[1]` `TX_BYPASS`, `[2]` `RX_DC_EN`, `[3]` `TX_CLIP_EN`, `[7:4]` `RX_DC_SHIFT` (clamped `4..14`) |
| `0x10` | `TX_CLIP_THRESH` | RW | `0x00007FF0` | `[14:0]` signed 16-bit symmetric TX clamp magnitude (`0..32767`) |
| `0x14` | `RX_CLIP_THRESH` | RW | `0x000007E0` | `[10:0]` 12-bit RX magnitude clip threshold (default `2016`) |
| `0x18` | `STAT_CTRL` | WO | `0x00000000` | Write `[0]=1` to clear RX/TX peak and clip counters |
| `0x1C` | `STATUS` | RO | `0x00000000` | `[0]` `l_clk_alive`, `[4:1]` `{tx_clip_en, rx_dc_en, tx_bypass, rx_bypass}`, `[5]` snapshot toggle |
| `0x20` | `RX_PEAK` | RO | `0x00000000` | `{rx_peak_q[15:0], rx_peak_i[15:0]}` |
| `0x24` | `RX_CLIP_CNT` | RO | `0x00000000` | Saturating RX clip event counter |
| `0x28` | `TX_PEAK` | RO | `0x00000000` | `{tx_peak_q[15:0], tx_peak_i[15:0]}` |
| `0x2C` | `TX_CLIP_CNT` | RO | `0x00000000` | Saturating TX clip event counter |
| `0x30` | `RX_DC_EST` | RO | `0x00000000` | `{rx_dc_q[15:0], rx_dc_i[15:0]}` (sign-extended 12-bit DC estimate) |
| `0x34` | `RX_SAMPLE_CNT` | RO | `0x00000000` | Free-running RX valid sample counter |
| `0x38` | `TX_SAMPLE_CNT` | RO | `0x00000000` | Free-running TX valid sample counter |

## Build and quick CLI usage

```bash
# 1. Tier-1 RTL simulation (TC-SIM-01..05)
projects/fpga-platform/tests/sim/run-sim.sh

# 2. Full Vivado 2026.1 synthesis + implementation for dfe_rf
projects/fpga-platform/scripts/build.sh plutosky_7020 dfe_rf

# 3. Runtime-load onto board via FPGA manager
BOARD_IP=192.168.5.200 projects/fpga-platform/scripts/load-bypass-fpga.sh \
  output/fpga-platform/plutosky_7020-dfe_rf/release/system_top.bit.bin

# 4. Run CSR selftest and read/control via devmem on the board
BOARD_IP=192.168.5.200 projects/fpga-platform/tests/hw/tc-hw-07-csr-selftest.sh
# Enable RX DC blocker (shift=6, RX_BYPASS=0, TX_BYPASS=1):
#   devmem 0x43C0000C 32 0x00000066
# Return to bit-exact bypass:
#   devmem 0x43C0000C 32 0x00000083
```
