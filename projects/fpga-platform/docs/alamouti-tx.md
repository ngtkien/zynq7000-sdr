# Synchronized Alamouti transmitter

**2026-12-17 · Integrated PlutoSky profile (`0x00060004`) and 600 s 2×2 conducted video gate verified**

The [TX datapath](../rtl/ofdm_mimo/ofdm_tx_mimo.v) produces one coded video stream on two synchronized transmit branches and runs inside the [board shell wrapper](../rtl/ofdm_mimo/user_slot_ofdm_tx_mimo.v) as the `ofdm_tx_mimo` profile (`VERSION = 0x00060004`) for a two-board link with the [MIMO receiver](ofdm-phy-slot.md). It is driven by the standalone [TX daemon](../../ofdm-link/rf-demos/standalone-node/pluto_ofdm_tx_daemon.c) (`--alamouti`) and the [conducted runner](../../ofdm-link/rf-demos/ofdm-ota/run_long_range_field.py) (`--m1-alamouti`). The [earlier cable test](../../ofdm-link/reports/rf-demos/m1-920-dual-path.md) used host-generated I/Q.

## Architecture

```text
100 MHz mailbox and packet clock
PSDU → encoder → interleaver → mapper → shared IFFT
     → two symbol memories → Alamouti pair formatter
     → 1024 × 49 dual-clock FIFO
10 MHz sample interface clock in the bench simulation
     → common 2.5 MSPS read strobe
     → independent branch gains → two matched polar CFR pipelines
     → one valid signal and four DAC lanes
```

The [existing modulator](../rtl/ofdm_phy/ofdm_tx_modulator.v) keeps its original default. With `PAIR_DATA=1` it emits an extra pilot-only symbol when the DATA symbol count is odd. L-SIG retains the original length. The [pair formatter](../rtl/ofdm_mimo/ofdm_tx_alamouti.v) uses the time-domain identity
`IFFT(conj(X))[n] = conj(x[(-n) mod 64])` to avoid a second IFFT. It regenerates the cyclic prefixes from circular indices.

| Field | TX1 | TX2 | Samples per branch |
|---|---|---|---|
| Short training | Repeated STF | Four-sample cyclic advance | 160 |
| Long training | GI32, L, GI16, L | GI32, L, −GI16, −L | 176 |
| L-SIG, frequency domain | S, −conj(S) | S, conj(S) | 160 |
| Each DATA pair, frequency domain | A, −conj(B) | B, conj(A) | 160 |

## Interface contract

- In the mailbox domain, write a little-endian PSDU including FCS, length 4 through 2044 bytes. Pulse start for one clock while idle. Keep the mailbox intact while busy. Standard rate codes for 6 through 54 Mbps are covered by simulation. The research 72 Mbps mode is unverified here.
- Keep `tx_gain_q10` within the desired common amplitude budget. The formatter does not automatically scale by 1/√2. For equal nominal total digital power relative to one unity-gain branch, start near 724/1024 per branch and measure actual RF power.
- The [playback stage](../rtl/ofdm_mimo/ofdm_tx_pair_dac.v) waits for 256 pairs before starting. The FIFO carries one final marker and four signed 12-bit samples. The TX clock and sample clock resets must be asserted together and released synchronously in each domain.
- In the sample domain, hold both gain trims (0 through 1024), clip enable and threshold steady for the packet. Gain 1024 is unity. The 64-bit output carries I0, Q0, I1, Q1 from most to least significant word, with the upper 12 bits of each word feeding the DAC. Consume only when valid. The board adapter must match that valid phase to the AD9361 request strobe.
- Completion follows the last valid output through the gain and CFR pipelines. Underrun is sticky until reset. Treat an underrun as a failed frame. Schedule interpacket gaps externally. Only one packet may be in flight.

## Reproduce the checks

Use the [platform environment](../README.md) with Vivado/xsim, Flatpak Octave, GCC, Python, NumPy, Pillow, FFmpeg with libx265 and the repository sample video. Start in the repository root.

```sh
./projects/ofdm-link/ofdm-link sim
projects/fpga-platform/tests/sim/run-sim-ofdm.sh
projects/fpga-platform/tests/sim/run-sim-tx-alamouti.sh

mkdir -p output/fpga-platform/synth_tx_mimo
cd output/fpga-platform/synth_tx_mimo
vivado -mode batch -source ../../../projects/fpga-platform/tests/sim/synth-tx-mimo.tcl -tclargs -route
```

| Check | Result |
|---|---|
| Existing Octave and OFDM RTL suites | 12/12 and 24/24 including independent TX decode |
| [Octave waveform comparison](../tests/sim/tb_tx_alamouti.sv) | 9/9 cases, 45,904 sample pairs, maximum component error one DAC count with FIFO stalls |
| [Playback test](../tests/sim/tb_tx_pair_dac.sv) | Two 1,152-byte PSDUs, 62,752 sample pairs, no intra-packet gaps or underruns, gain trims 1024 and 512 |
| [Independent host decode](../tests/sim/check_tx_mimo.py) | Both branches, TX1 alone and TX2 alone each passed with CFR bypassed and enabled. All six recovered the exact video packet and a valid FCS. |
| Standalone synthesis | 3,944 LUTs, 4,848 registers, 3.5 BRAM tiles and 24 DSPs |
| Standalone routing | 8,232/8,232 routable nets, setup slack +1.293 ns and hold slack +0.081 ns |
| Clock crossings | Two CDC-6 warnings on Gray-pointer buses. Both met 4 ns skew constraints with 0.771 ns and 0.812 ns observed skew. No critical crossings reported. |

The test uses the same packet twice. The CFR threshold of 12,000 intentionally exercises clipping. Combined EVM was −58.76 dB in bypass and −23.17 dB with clipping. Select the operating threshold from measured RF distortion and peak power. The 31,376 samples occupy 12.5504 ms at 2.5 MSPS before any gap or software overhead.

The [routing script](../tests/sim/synth-tx-mimo.tcl) constrains internal clocks and synchronizers. Inspect `routed.rpt`, `skew.rpt`, `cdc.rpt` and `route_status.rpt` together. Out-of-context results exclude board I/O timing, the receiver, AXI interconnect and the rest of the design.

## Full-system PlutoSky integration (`ofdm_tx_mimo`)

The [shell wrapper](../rtl/ofdm_mimo/user_slot_ofdm_tx_mimo.v) integrates `ofdm_tx_mimo` into [the PlutoSky block design](../boards/plutosky_7020/system_bd.tcl) at `0x43C00000` (`MAGIC = 0x44464531`, `VERSION = 0x00060004`) with synchronous two-domain reset coordination, a 20-cycle valid hold pipeline (`tick_pipe`) aligned to `axi_ad9361/dac_valid_i0`, an extra `l_clk` pipeline register (`rd_d1`) between the async FIFO BRAM and DSP48E1 gain multipliers for 250 MHz closure, and [board CDC constraints](../rtl/ofdm_mimo/ofdm_tx_mimo_cdc.xdc).

```sh
projects/fpga-platform/scripts/build.sh plutosky_7020 ofdm_tx_mimo
```

| Full-system check (`plutosky_7020-ofdm_tx_mimo`) | Result |
|---|---|
| `user_slot_0` synth utilization | 4,192 LUTs (7.88%), 5,216 registers (4.90%), 3.5 BRAM tiles (2.50%), 24 DSPs (10.91%) |
| Full-system placed utilization | 16,627 LUTs (31.25%), 26,929 registers (25.31%), 5.5 BRAM tiles (3.93%), 96 DSPs (43.64%) |
| Post-route timing (`timing_impl.log`) | `WNS +0.111 ns` (`rx_clk` 250 MHz), `WNS +0.204 ns` (`clk_fpga_0` 100 MHz), `WHS +0.031 ns`, 0 failing endpoints |
| Bus skew (`fpga_platform_bus_skew.rpt`) | `wr_gray` 0.831 ns (slack +3.169 ns), `rd_gray` 0.733 ns (slack +3.267 ns) vs 4.000 ns limit |
| CDC (`fpga_platform_cdc.rpt`) | 48 `user_slot_0` rows, 0 critical or unsafe paths, 0 `LUTAR-1` warnings, 0 XDC critical warnings |
| Interface simulation ([tb_tx_mimo_slot.sv](../tests/sim/tb_tx_mimo_slot.sv)) | Pass: AXI mailbox, 128-sample gap, busy-write protection, raw DMA bypass restore |

## Conducted 2×2 hardware validation

Verified on the two-board conducted bench (`192.168.5.201` running `ofdm_tx_mimo` `0x00060004` → `192.168.5.200` running `ofdm_rx_mimo` `0x00050103`, TX1 via 30 dB pad at 70 dB atten, TX2 via 20 dB pad at 81 dB atten, 920 MHz, 2.5 MSPS Alamouti BPSK 1/2, RX gain 55 dB, H.265 720p15 at 275 kbps, 6+3 GF(256) FEC). Note: short 15–20 s runs report lower whole-run `fps_avg` due to initial SSH/AD9361/encoder startup latency before the first decoded frame, while live steady-state decode ran at ~15 fps.

| Hardware run | Duration (`duration_s`) | Frames (avg / live fps) | FCS ok / bad (PER) | Blocks ok / drop / CRC err | Max frame gap | TX status (`0x98`) | Artifact |
|---|---:|---:|---:|---:|---:|---:|---|
| Dual-branch smoke (CFR off) | 20 s (`28.4 s`) | 268 (9.43 / 15.32) | 1,177 / 1 (0.085%) | 131 / 0 / 0 | 259.5 ms | `0x04990000` (0 err) | [smoke-both-20s](../../ofdm-link/results/alamouti-tx-hw-2026-12-17/smoke-both-20s/summary.json) |
| TX1-only survivability (`tx0`) | 15 s (`17.4 s`) | 200 (11.47 / 15.13) | 907 / 0 (0.0%) | 101 / 0 / 0 | 264.7 ms | `0x08240000` (0 err) | [branch-tx0-15s](../../ofdm-link/results/alamouti-tx-hw-2026-12-17/branch-tx0-15s/summary.json) |
| TX2-only survivability (`tx1`) | 15 s (`17.4 s`) | 192 (11.02 / 15.36) | 886 / 0 (0.0%) | 98 / 0 / 0 | 262.8 ms | `0x0B9A0000` (0 err) | [branch-tx1-15s](../../ofdm-link/results/alamouti-tx-hw-2026-12-17/branch-tx1-15s/summary.json) |
| Dual-branch + Polar CFR (`12000`) | 15 s (`17.4 s`) | 200 (11.52 / 15.11) | 908 / 1 (0.11%) | 101 / 0 / 0 | 260.3 ms | `0x0F260000` (0 err) | [cfr-both-15s](../../ofdm-link/results/alamouti-tx-hw-2026-12-17/cfr-both-15s/summary.json) |
| Continuous 60 s (CFR `0x4800`) | 60 s (`62.4 s`) | 876 (14.03 / 15.35) | 3,538 / 0 (0.0%) | 393 / 0 / 0 | 286.7 ms | `0x1CF80000` (0 err) | [run-60s](../../ofdm-link/results/alamouti-tx-hw-2026-12-17/run-60s/summary.json) |
| **10-minute gate (CFR `0x4800`)** | **600 s (`602.4 s`)** | **8,971 (14.89 / 15.13)** | **34,729 / 0 (0.0%)** | **3,859 / 0 / 0** | **286.2 ms** | **`0xA4A10000` (0 err)** | [soak-600s](../../ofdm-link/results/alamouti-tx-hw-2026-12-17/soak-600s/summary.json) |

In the 600 s gate, block delivery latency was `100.84 ms` (p95) and `106.21 ms` (max), `rx0/rx1` idle/signal levels matched at `−54.5 / −54.8 dBFS` (`+2.39 dB` MRC ratio), and all `34,729` transmitted packets were recovered with zero FEC erasures, zero dropped blocks, zero TX FIFO underruns, and zero rejected register writes.

## Open items before outdoor OTA

- Matched-total-power SISO vs 2×2 Alamouti comparison and intentional deep-fade / asymmetric cable-loss testing on hardware remain to be run before outdoor flight trials.
