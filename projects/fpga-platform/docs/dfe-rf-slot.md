# User DSP slot — `dfe_rf` profile v2.1 (`@0x43C00000`)

Reference for the `dfe_rf` v2.1 profile (`VERSION = 0x00020101`) implemented in
`projects/fpga-platform/rtl/user_slot/`. It extends the PlutoSky 7020 `bypass` shell with
a runtime-controllable RF front-end DSP slot spliced into AD9361 channel 0 on `l_clk`,
controlled over AXI4-Lite at `0x43C00000`.

## Architecture

```mermaid
flowchart TD
    subgraph RX["RX Ch0 Datapath (7 l_clk cycles active and RX_BYPASS=1)"]
        ADC["axi_ad9361 RX ch0 (12-bit signed I/Q)"]
        DC["dfe_dc_blocker (1st-order shift IIR)"]
        IQ["dfe_iq_comp (2x2 Q2.14 RX IQ imbalance comp)"]
        RXPM["dfe_pwr_meter (EWMA power + peak/clip telemetry)"]
        RXFIR["rx_fir_decimator"]
        ADC --> DC --> IQ --> RXPM --> RXFIR
    end

    subgraph TX["TX Ch0 Datapath (17 l_clk cycles active and TX_BYPASS=1)"]
        TXFIR["tx_fir_interpolator ch0 (16-bit signed I/Q)"]
        CFR["dfe_tx_cfr_ramp (Polar vector CFR / hard clip + smooth ramp/mute)"]
        TXPM["dfe_pwr_meter (EWMA power + TX peak/clip telemetry)"]
        DAC["axi_ad9361 DAC ch0 (dac_data_i0/q0)"]
        TXFIR --> CFR --> TXPM --> DAC
    end

    subgraph CTRL["Control & Telemetry CDC"]
        PS7["sys_ps7 M_AXI_GP0 @ 0x43C00000 (100 MHz, 4 KiB)"]
        CSR_AXI["user_slot_axi_csr AXI4-Lite (s_axi_aclk, 100 MHz, l_clk=0 safe)"]
        CSR_LCLK["user_slot_axi_csr CDC shadow (l_clk, up to 250 MHz)"]
        PS7 -->|"AXI4-Lite"| CSR_AXI
        CSR_AXI <-->|"Closed-loop toggle CDC"| CSR_LCLK
    end

    CSR_LCLK -. "RX config & telemetry" .-> RXPM
    CSR_LCLK -. "TX config & telemetry" .-> TXPM
```

Out of reset (`CTRL = 0x00000083`), both `RX_BYPASS` (`bit 0`) and `TX_BYPASS` (`bit 1`) are
enabled so the data plane is bit-exact with `bypass` at matched constant latency
(**7 `l_clk` cycles on RX**, **17 `l_clk` cycles on TX** in both active DSP and bypass modes).
Note: `dfe_rx_iq` uses `adc_valid_i0` as its pipeline advance strobe while `dfe_tx_cfr_ramp`
and TX telemetry advance on `dac_valid_i0` (under `TX_BYPASS=0`, all TX sub-stages — Polar
CFR or hard clip, smooth burst ramp/gate, and TX mute — run in series with constant
17-cycle pipeline latency).

**Channel alignment:** Only channel 0 (`i0/q0`) goes through `user_slot_0`. Channel 1
(`i1/q1`) connects directly between `axi_ad9361` and `cpack` / `tx_upack` with zero slot
latency, so ch0 is delayed relative to ch1 by 7 `l_clk` cycles on RX and 17 `l_clk` cycles
on TX when both channels are enabled simultaneously.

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
| `0x04` | `VERSION` | RO | `0x00020101` | Major `0x0002`, minor `0x01`, profile `0x01` (`dfe_rf` v2.1) |
| `0x08` | `SCRATCH` | RW | `0x00000000` | General-purpose 32-bit scratch register |
| `0x0C` | `CTRL` | RW | `0x00000083` | `[0]` `RX_BYPASS`, `[1]` `TX_BYPASS`, `[2]` `RX_DC_EN`, `[3]` `TX_CLIP_EN`, `[7:4]` `RX_DC_SHIFT` (clamped `4..14`), `[8]` `RX_IQ_EN`, `[9]` `TX_CFR_MODE` (`1`=Polar vector CFR, `0`=hard component clip), `[10]` `TX_GATE_EN` (enable smooth TX ramp), `[11]` `TX_BURST_MUTE` (`1`=ramp down/mute when `TX_GATE_EN=1`) |
| `0x10` | `TX_CLIP_THRESH` | RW | `0x00007FF0` | `[14:0]` signed 16-bit symmetric TX clamp / Polar magnitude limit (`0..32767`) |
| `0x14` | `RX_CLIP_THRESH` | RW | `0x000007E0` | `[10:0]` 12-bit RX magnitude clip threshold (default `2016`) |
| `0x18` | `STAT_CTRL` | WO | `0x00000000` | Write `[0]=1` to clear RX/TX peak, clip, and EWMA power accumulators |
| `0x1C` | `STATUS` | RO | `0x00000000` | `[0]` `l_clk_alive` (self-clearing heartbeat watchdog; clears if `l_clk` stalls ≥ 512 `s_axi_aclk` cycles), `[4:1]` `CTRL[3:0]`, `[5]` snapshot toggle, `[6]` `cfg_busy`, `[10:7]` `CTRL[11:8]` |
| `0x20` | `RX_PEAK` | RO | `0x00000000` | `{rx_peak_q[15:0], rx_peak_i[15:0]}` |
| `0x24` | `RX_CLIP_CNT` | RO | `0x00000000` | Saturating RX clip event counter |
| `0x28` | `TX_PEAK` | RO | `0x00000000` | `{tx_peak_q[15:0], tx_peak_i[15:0]}` |
| `0x2C` | `TX_CLIP_CNT` | RO | `0x00000000` | Saturating TX clip event counter |
| `0x30` | `RX_DC_EST` | RO | `0x00000000` | `{rx_dc_q[15:0], rx_dc_i[15:0]}` (sign-extended 12-bit DC estimate) |
| `0x34` | `RX_SAMPLE_CNT` | RO | `0x00000000` | Free-running RX valid sample counter |
| `0x38` | `TX_SAMPLE_CNT` | RO | `0x00000000` | Free-running TX valid sample counter |
| `0x3C` | `RX_PWR_AVG` | RO | `0x00000000` | `[31:0]` unsigned EWMA of `I^2 + Q^2` at RX output (12-bit ADC scale, full-scale `~2 * 2047^2`) |
| `0x40` | `TX_PWR_AVG` | RO | `0x00000000` | `[31:0]` unsigned EWMA of `I^2 + Q^2` at TX input/output `(I>>>4)^2 + (Q>>>4)^2` |
| `0x44` | `RX_IQ_GAIN_PHS` | RW | `0x00004000` | `{rx_iq_phase_c[15:0], rx_iq_gain_i[15:0]}` signed Q2.14 (`0x4000` = `1.0`) |
| `0x48` | `RX_IQ_GAIN_Q` | RW | `0x00004000` | `[15:0]` signed Q2.14 `rx_iq_gain_q` (`0x4000` = `1.0`) |
| `0x4C` | `TX_RAMP_STEP` | RW | `0x00000100` | `[15:0]` Q0.14 envelope ramp step per `dac_valid` (`256` = 64-sample ramp) |

## Build and quick CLI / GUI usage

```bash
# 1. Tier-1 RTL simulation (TC-SIM-01..08)
projects/fpga-platform/tests/sim/run-sim.sh

# 2. Full Vivado 2026.1 synthesis + implementation + boot.bin for dfe_rf
projects/fpga-platform/scripts/build.sh plutosky_7020 dfe_rf && \
  projects/fpga-platform/scripts/package-boot.sh \
    output/fpga-platform/plutosky_7020-dfe_rf \
    output/fpga-platform/plutosky_7020-dfe_rf/release

# 3. Runtime-load onto board via FPGA manager
BOARD_IP=192.168.5.200 projects/fpga-platform/scripts/load-bypass-fpga.sh \
  output/fpga-platform/plutosky_7020-dfe_rf/release/system_top.bit.bin

# 4. Run CSR selftest and A/B DSP hardware test on the board
BOARD_IP=192.168.5.200 projects/fpga-platform/tests/hw/tc-hw-07-csr-selftest.sh --profile dfe_rf
python3 projects/fpga-platform/tests/hw/tc-hw-dfe-dsp.py --board-ip 192.168.5.200

# 5. Live telemetry & control in stage_monitor.py
#    Open the "FPGA & RF HW" tab in projects/ofdm-link/rf-demos/qpsk-live-video/stage_monitor.py
#
# Quick devmem examples:
#   Enable RX DC blocker + RX IQ comp (shift=6, RX_BYPASS=0, TX_BYPASS=1):
#     devmem 0x43C0000C 32 0x00000166
#   Enable TX Polar CFR + Smooth Ramp (TX_BYPASS=0, TX_CLIP_EN=1, TX_CFR_MODE=1, TX_GATE_EN=1):
#     devmem 0x43C0000C 32 0x00000689
#   Return to bit-exact bypass:
#     devmem 0x43C0000C 32 0x00000083
```

## Long-range UAV video integration (2026-12-14)

The DFE slot is the data-plane front-end embedded in the long-range OFDM profiles used for
the 1 km / >5 km UAV video PoC (`ofdm_trx_siso` `0x00050002` on the TX board and
`ofdm_rx_mimo` `0x00050103` on the ground RX board):

- `ofdm_phy` / `ofdm_trx_siso`: ch0 `dfe_dc_blocker` + `dfe_iq_comp` + `dfe_pwr_meter` on
  RX and `dfe_tx_cfr_ramp` (Polar CFR + smooth burst ramp) + `dfe_pwr_meter` on TX.
- `ofdm_rx_mimo`: the full DFE chain on **both** ch0 and ch1 (`0x44/0x48/0xAC/0xB0` IQ
  compensation CSRs, `0x3C/0xA4/0x40` power telemetry) with matched 7-cycle RX latency.

Re-verification for the long-range review (2026-12-14): Tier-1 RTL simulation
`tests/sim/run-sim.sh` **8/8 PASS** (`TC-SIM-01..08`, Polar CFR 0.003 deg, RX IQ IRR
78.6 dB). In the conducted long-range bench (30 dB pad + TX attenuation, 2.495 GHz,
2.5/5 MSPS OFDM, SISO/1x2 MRC profiles, H.265 video) the DFE was active on every run: TX
`CTRL=0x00000289` (`TX_CLIP_THRESH=0x00004800`, Polar CFR, 29,313 CFR clips at the 100 dB
equivalent-loss point) and RX `CTRL=0x00000084` (RX DC blocker). A CFR ON/OFF A/B at
100 dB equivalent loss decoded error-free in both cases (538/0 vs 531/0 FCS-OK PSDUs),
confirming the CFR protects the TX envelope without link penalty. See
[`projects/ofdm-link/reports/rf-demos/long-range-modulation-review.md`](../../ofdm-link/reports/rf-demos/long-range-modulation-review.md)
for the full modulation review, link budgets and bench sweep.

## Measured v2.1 (`0x00020101`) verification (2026-12-05)

- **RTL simulation (`TC-SIM-01..08`, `projects/fpga-platform/tests/sim/run-sim.sh`):** **8/8 PASS**.
- **Vivado 2026.1 (`plutosky_7020 / dfe_rf`, `0x00020101`):** `WNS = +0.120 ns`, `TNS = 0.000 ns` (`0/61123`), `WHS = +0.023 ns`, `THS = 0.000 ns` (`0/60683`), `WPWS = +0.264 ns`; `14,028` LUT (`26.37%`), `25,784` FF (`24.23%`), `2.5` BRAM (`1.79%`), `84` DSP (`38.18%`), `system_top.bit.bin` `2,448,496` bytes.
- **Live PlutoSky 7020 hardware (`.200` and `.201` via `load-bypass-fpga.sh`, `9.02.b`):**
  - `TC-HW-01` `5/5`, `TC-HW-02` `4/4`, `TC-HW-07` `8/8` (`VER=0x00020101`), `TC-HW-04` `0` bit errors across `101,606,784` bits on both boards, `TC-HW-05a` (`SOAK_MINUTES=2`) `0` DMA overflows/underruns on both boards.
  - `tc-hw-dfe-dsp.py` **PASS** on both boards (`output/fpga-platform/hw-logs/tc_hw_dfe_v21_{200,201}.json`): DC blocker `mean=(0.0, 0.0)`, Polar CFR `phase_rms=0.062 deg` vs `11.298 deg` rectangular clip, burst mute `0` -> `1400`, RX IQ `IRR +80.53 dB` (`.200`, `16.69 -> 97.22 dB`) and `+80.59 dB` (`.201`, `16.69 -> 97.28 dB`).
