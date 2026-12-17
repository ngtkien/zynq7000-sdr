# Block design — PlutoSky 7020 bypass profile

Reference for the Vivado design `boards/plutosky_7020/system_bd.tcl`
builds: blocks, clocks, addresses, and traps. Read this before changing
HDL — most failures are wiring, not a single IP.

External reference (same board class, independent reconstruction):
[Fishball7020 stock block design](https://matsvandamme.github.io/fishball7020-fpga-devkit/block-design/).
Where this document disagrees with Fishball, **this repo's TCL wins**.

## Sample journey (RX)

| Stage | What happens |
|---|---|
| AD9361 | Antenna → baseband; 12-bit I/Q × 2 RX channels |
| LVDS | Six differential lanes each way into the FPGA |
| `axi_ad9361` | Clock/frame recovery, 12→16 sign-extend, DC/IQ hooks; four streams |
| `rx_fir_decimator` | ÷8 FIR on **channel 0 only** (I0/Q0); bypassed by default (`active`=0) |
| `cpack` | Packs enabled channels into one 64-bit stream |
| RX DMA | Writes DDR; Linux IIO serves `cf-ad9361-lpc` |

Entire datapath runs on `l_clk` from the AD9361 (rate tracks sample rate).
Any user logic between `axi_ad9361` and the packers must live in that domain.

### How this differs from Fishball default

| Topic | This repo (bypass / upstream wiring) | Fishball default |
|---|---|---|
| RX FIR channels | **2** (I0/Q0). Channel 1 feeds `cpack` **direct** from `axi_ad9361` | **4** (both RX through FIR; their patch `0021`) |
| `axi_tdd` | **Kept** at `0x7C440000` (disabled in normal FDD) | Depends on their factory tree |
| User DSP slot | AXI-Lite `@0x43C00000` (`dfe_rf` / `sa_fft` / `sa_fft8k` / `ofdm_phy` on ch0; omitted in `bypass`) | Their own optional patches |
| Toolchain | Vivado **2026.1** + `hdl_2026_r1` | Their factory target uses Vivado 2022.2 |

Engaging RX decimation while channel 1 is unfiltered (our wiring) samples
ch1 at full rate against a ÷8 strobe from ch0 — same upstream trap Fishball
documents. Prefer AD9361/on-chip filters from userspace until a `dfe_rf` /
both-channel FIR profile lands.

### Channel alignment & user slot latency

Only channel 0 (`i0/q0`) passes through `user_slot_0` in `dfe_rf`, `sa_fft`/`sa_fft8k` and `ofdm_phy`
(`7 l_clk` cycles RX latency, `17 l_clk` cycles TX latency — constant in both
active DSP and `RX_BYPASS=1`/`TX_BYPASS=1` when `ofdm_gate_en=0`). Channel 1
(`i1/q1`) never enters `user_slot_0`:

- In `dfe_rf`, ch1 connects directly between `axi_ad9361` and `cpack` /
  `tx_upack` with zero slot delay, so ch0 and ch1 are skewed by 7 `l_clk` (RX) /
  17 `l_clk` (TX) if both channels are captured or driven together.
- `sa_fft`/`sa_fft8k` are RX-only and keep the ch0 pass-through at one `l_clk` cycle; the 8192-point `sa_fft8k` build wraps the same slot with `LOG2_N=13`; its
  DDC/FFT tap does not affect ch1 or the TX path. See
  [`sa-fft-slot.md`](sa-fft-slot.md).
- In `ofdm_phy`, `system_bd.tcl` ties `cpack/enable_2..3` (ch1) to `GND` to
  enforce single-channel capture and prevent ch0/ch1 skew (especially when
  `ofdm_gate_en=1`).

## TX path (mirror + traps)

TX is the reverse through `tx_upack` → optional `tx_fir_interpolator` →
`axi_ad9361`. Linux device: `cf-ad9361-dds-core-lpc`.

**Alignment (Fishball, verified against ADI cores):** RX samples are
right-aligned (12-bit sign-extended into 16). TX DAC takes the **top** 12
bits (`dma_data[15:4]`). Scale TX to ±32767, not ±2047 (~24 dB).

**Do not engage the fabric TX interpolator on this board** (set DAC
`sampling_frequency` to 1/8 of the AD9361 rate). Upstream wiring ORs
interpolator valid with ch1 DAC valid into `tx_upack/fifo_rd_en`, so the
packer is read too fast and a DMA tone through the interpolator goes silent.
Use AD9361 digital filters / full-rate DMA instead. Same warning as Fishball.

## IP blocks

### `sys_ps7`

Zynq PS: DDR MT41K256M16 32-bit 1 GiB, ENET0 RGMII, UART1 console, SD0,
QSPI 16 MiB, USB0, SPI0 via EMIO to AD9361. `FCLK0`=100 MHz (AXI),
`FCLK1`=200 MHz (IODELAY only). DMAs use `S_AXI_HP1` (RX) and `S_AXI_HP2` (TX).

Do not retune DDR `PCW_UIPARAM_DDR_*` without a PCB reason — wrong values
fail boot.

### `axi_ad9361`

| Parameter | Value | Notes |
|---|---|---|
| `ID` | 0 | Driver gates streaming on `ID==0` |
| `CMOS_OR_LVDS_N` | 0 | Board is LVDS |
| `MODE_1R1T` | 0 | 2R2T |
| `ADC_INIT_DELAY` | 30 | Initial RX IODELAY taps |

### Filters / packers / DMA

- `rx_fir_decimator` / `tx_fir_interpolator`: ADI FIR hierarchies, rate 8,
  coefficients from `util_fir_int/coefile_int.coe`. Bypass mux from
  `up_adc_gpio_out` / `up_dac_gpio_out` bit 0.
- `util_cpack2` / `util_upack2`: 4×16 → 64-bit and back. `cpack/fifo_wr_en`
  comes from `rx_fir_decimator/valid_out_0` only.
- `axi_ad9361_adc_dma` @ `0x7C400000` (FIFO→DDR, HP1).
- `axi_ad9361_dac_dma` @ `0x7C420000` (DDR→stream, HP2, `CYCLIC=1`).

### Glue

`axi_iic_main` @ `0x41600000`, `axi_spi` @ `0x7C430000` (PL SPI for header —
AD9361 control is still PS SPI0 EMIO). `axi_tdd_0` @ `0x7C440000`.

## Clocks

| Clock | Source | Constraint / rate | Drives |
|---|---|---|---|
| `l_clk` / `rx_clk` | AD9361 via `axi_ad9361` | XDC period **4.000 ns** (250 MHz) | Datapath, packers, `user_slot`, DMA fabric ports |
| `sys_cpu_clk` | PS7 `FCLK_CLK0` (`system_sys_ps7_0.xdc`) | **100 MHz** (10.000 ns) | AXI-Lite interconnects, DMA MM side, `user_slot` CSR |
| `sys_200m_clk` | PS7 `FCLK_CLK1` (`system_sys_ps7_0.xdc`) | **200 MHz** (5.000 ns) | `axi_ad9361/delay_clk` only |

In 2R2T LVDS, `l_clk` is ~2× sample rate with `adc_valid` every other cycle (up to 61.44 MHz in 1R1T or 122.88 MHz in 2R2T; closed conservatively at **250 MHz / 4.000 ns**). `bypass`, `dfe_rf`, and `ofdm_phy` close with zero unclocked endpoints (`no_clock = 0`), zero TNS/THS, and positive WNS/WHS across all intra-clock and CDC paths (`user_slot_cdc.xdc`, plus `ofdm_phy_cdc.xdc` for `ofdm_phy`).

## Address map (vendor-compatible)

| Base | Block | Linux |
|---|---|---|
| `0x41600000` | `axi_iic_main` | I²C |
| `0x79020000` | `axi_ad9361` | `cf-ad9361-lpc` / DDS at +`0x4000` |
| `0x7C400000` | RX DMA | `7c400000.dma` |
| `0x7C420000` | TX DMA | `7c420000.dma` |
| `0x7C430000` | `axi_spi` | PL QSPI master |
| `0x7C440000` | `axi_tdd_0` | TDD (24-bit `TDD_SYNC` counter) |
| `0x43C00000` | `user_slot_0` | Profile-dependent slot (omitted in `bypass`; `dfe_rf` v2.1 `0x00020101`, `sa_fft` v1.0 `0x0001000A` / `sa_fft8k` `0x0001000B` with a 128 KiB window, or `ofdm_phy` v4.2 `0x00040202`) |

Moving a base without a matching device-tree change breaks the vendor rootfs
path — bypass profile must keep these addresses.

## What you can change (ambition order)

1. Retune `.coe` for RX FIR (point RX/TX at different files; regenerate BD).
2. Insert logic on ch0 before/after `rx_fir_decimator` on `l_clk`; pass
   `enable`/`valid` carefully.
3. Route both RX channels through FIR (Fishball `0021` style) as a dedicated
   profile — do not silently change bypass.
4. Add AXI-Lite user slot @ `0x43C00000` + DT node when leaving vendor rootfs
   or with a DT overlay.
5. `dfe_rf` profile: DC/clip/CFR in the slot with A/B vs bypass.

## What not to touch

- PS7 DDR parameters for this PCB.
- `axi_ad9361` `ID` / `CMOS_OR_LVDS_N`.
- AXI bases without DT updates.
- `cpack/fifo_wr_en` wiring unless intentionally changing ch1 timing.
- Engaging TX fabric interpolator (see above).

## Fingerprints after a runtime load

On vendor `v0.38`, stock DDS probes as **9.01.b**. After loading this
repo's bypass `bit.bin`, dmesg shows **9.02.b** (`hdl_2026_r1` core). That
version bump is a quick PL identity check; see `docs/runtime-load.md`.
