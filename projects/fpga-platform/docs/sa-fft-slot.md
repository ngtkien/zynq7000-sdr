# `sa_fft` slot — on-chip spectrum analyzer for PlutoSky 7020

Profiles `sa_fft` (4096-bin, VERSION `0x0001000A`) and `sa_fft8k` (8192-bin,
VERSION `0x0001000B`) turn the user slot at `0x43C00000`
into a DDC + 4096-point FFT spectrum engine. The host keeps the raw libiio
path as a fallback (`--source iio`, the default); `--source pl` consumes the
frames produced by this slot through the on-board `sa_daemon`.

The ADC ch0 stream still passes through the slot bit-exactly. The spectrum
tap is passive: the vendor receive chain, the DAC path and the 2R2T stream are
untouched.

## Datapath

```
l_clk domain (AD9361 interface clock)
  adc_i0/q0 ──► sa_nco_mixer (32-bit FTW, interpolated quarter-wave ROM)
            ──► sa_cic_decim (N=4, R=2^DECIM, 48-bit integrators)
            ──► ofdm_async_fifo (4096 x 32, decimated IQ)
sys_cpu_clk domain (100 MHz)
  ──► sa_window (rect/Hann/Hamming/Blackman/Nuttall)
  ──► sa_fft_engine (4096-pt in-place DIT radix-2 FFT, 18-bit I/Q)
  ──► |X|^2 -> 0.01 dBFS ROM -> banked spectrum RAM
```

Pipeline depths for timing closure: NCO mixer 10 `l_clk` cycles (index, ROM,
difference, interpolate, add, sign, operand copy, multiply, sum, saturate), CIC
comb 8 cycles (one 48-bit subtract per stage, two-step barrel shift, saturate),
window 4 `sys_cpu_clk` cycles (ROM, interpolate, coefficient, multiply), FFT 3
cycles per butterfly with a phase-accumulator twiddle precomputed during the
previous butterfly. Stage boundary registers feeding DSPs are marked
`DONT_TOUCH`; the FFT RAM lives in `sa_ram_tdp`. Synthesis results: slot
standalone at 100 MHz / 250 MHz closes with WNS +0.186 ns, WHS +0.037 ns, using
3,372 LUTs, 17 RAMB36 and 24 DSPs. In the full `plutosky_7020` top-level,
`clk_fpga_0` closes at WNS +0.160 ns (0 failing endpoints); the only remaining
`rx_clk` violations are the 19 pre-existing ADI `tx_fir_interpolator`/DAC-DMA
endpoints (WNS -0.995 ns) that are identical in the bypass/dfe/ofdm reports.

The FFT runs at `sys_cpu_clk` with a sparse clock enable (one sample per
decimated input sample), so no FFT logic is timed at `l_clk` and the slot
closes timing at the existing 100 MHz constraint.

### Scaling and levels

* The CIC output is shifted by `4*log2(R)` and saturated to 16 bits.
* The FFT applies one rounding `>>1` per stage, i.e. overall `1/N`.
* Bins are stored in dBFS relative to a 16-bit full-scale complex tone:
  `db01 = 1000*log10(|X|^2) - 11439`, clipped to `[-32768, 32767]`.
* A Hann-windowed on-bin complex tone of amplitude `A` reads
  `20*log10(0.5*A/32768)` dBFS (verified in simulation: 8000 -> -18.49 dBFS,
  theory -18.44 dBFS).

### Throughput

* One butterfly costs three `sys_cpu_clk` cycles (read, compute with registered
  write data, write), so a frame is `12 * 2048 * 3 = 73728` cycles (~0.74 ms)
  plus a 4096-cycle dump (~0.78 ms total busy).
* The engine therefore sustains `fs_dec <= ~4.5 MSPS`. The default operating
  point is `fs_dec = 960 kSPS` (61.44 MSPS ADC / R=64), giving
  `RBW = 234.375 Hz` and a 0.96 MHz complex span. 1.92 MSPS (R=32) works for
  the DSP core, but the AXI-Lite daemon copy (~2 ms for 16 KiB) misses the
  2.13 ms frame window; a burst AXI/DMA transport is future work. DECIM=2^7
  (R=128) gives 117.19 Hz RBW over a 480 kHz span (live-verified).
* The host `--source pl` path primes one `read_rx_block()` at startup and keeps
  the device context open (defensive: on this vendor firmware the ADC streams
  to the PL without it, but the prime also sets the RX rate/gain consistently).
* `DECIM` below 4 (R<4) is not supported by the FFT pacing and is clamped to
  R=4 in hardware.

### CIC droop

The 4th-order CIC droops up to ~15.6 dB at the decimated Nyquist edge. The
daemon applies the analytic inverse response per bin
(`H(f) = [sin(pi f R/fs_in) / (R sin(pi f/fs_in))]^4`, clamp 0..40 dB), so the
delivered trace is flat except at the last few percent of the band where the
correction boosts the noise floor.

## Register map (AXI-Lite, base `0x43C00000`, ADDR_WIDTH 17)

| Offset | Name | Access | Description |
| --- | --- | --- | --- |
| `0x000` | MAGIC | RO | `0x44464531` |
| `0x004` | VERSION | RO | `0x0001000A` (`sa_fft`), `0x0001000B` (`sa_fft8k`) |
| `0x008` | CTRL | RW | b0 RX pass-through (always on), b2 SA engine enable (reset 0) |
| `0x00C` | STATUS | RO | b0 l_clk alive, b1 FFT busy, b2 FIFO overflow, b3 last committed frame is zero-span |
| `0x010` | NCO_FTW | RW | 32-bit phase increment; quasi-static CDC to `l_clk` |
| `0x014` | DECIM | RW | log2(R), clamped to 2..8 |
| `0x018` | FFT_CFG | RW | `[2:0]` window (0 rect, 1 Hann, 2 Hamming, 3 Blackman, 4 Nuttall); `[7:4]` readback returns the build's log2N (12 for `sa_fft`, 13 for `sa_fft8k`) |
| `0x01C` | TRIG_CFG | RW | b0 trigger enable, b1 edge (0 rising, 1 falling), `[31:16]` signed threshold level in 0.01 dBFS |
| `0x020` | FS_DEC | RW | decimated sample rate in Hz (host/daemon supplied) |
| `0x024` | RBW | RW | `FS_DEC / N_FFT` in Hz |
| `0x028` | SPAN | RW | span in Hz (equals the complex Nyquist span by default) |
| `0x02C` | PEAK_LEVEL | RO | signed 0.01 dBFS peak of the last frame |
| `0x030` | PEAK_BIN | RO | bin index of the peak |
| `0x034` | SEQ | RO | committed frame counter |
| `0x038` | DROPS | RO | FIFO-full events |
| `0x03C` | BANK | RO | bank holding the last committed frame (0/1) |
| `0x040` | CENTER_LO | RW | center frequency, low 32 bits |
| `0x044` | CENTER_HI | RW | center frequency, high 32 bits |
| `0x048` | FRAME_DIV | RW | reserved |
| `0x04C` | DETECTOR | RW | detector id echoed in the frame header |
| `0x050` | TRIG_TS | RO | bin index of the first trigger crossing in the last committed zero-span frame (`0xFFFFFFFF` = none) |
| `0x054` | TRACE | RW | b0 clear the max-hold (auto-clear), b1 enable the PL max-hold trace |
| `0x058` | ZSPAN | RW | b0 enable the PL zero-span power trace, `[13:8]` log2 decimated samples per power sample (clamped 4..10, reset 6) |

`CTRL` resets to `0x00000001` (pass-through, SA engine idle). The daemon writes
`0x00000005` to enable spectrum capture.
The enable passes through two sample-clock registers. NCO and decimation
updates use a request and acknowledgement. Writes during a stopped clock
coalesce into the latest pair, which is applied after restart.

## Spectrum buffer

Two banks of 8192 32-bit words, one bin per word (int16 in `[15:0]`):

* bank 0: `0x10000 + bin*4`
* bank 1: `0x18000 + bin*4`

The PL writes the inactive bank and flips `BANK` on the last bin of a frame.
The previous bank becomes writable at that point. Readers must check that
`SEQ` remains unchanged across all metadata reads and the sample copy.

## Wire frame format (UDP, `sa_daemon`)

The daemon builds the same frame the host's `pack_pl_frame()` produces:

```
16 x u32 little-endian header
  w0  magic 0x53414646
  w1  (version 1 << 16) | 16
  w2  seq
  w3  n_fft
  w4  n_used
  w5  fs_dec
  w6  rbw_hz (zero-span: decimated sample rate)
  w7  center_hz low
  w8  center_hz high
  w9  span_hz (zero-span: 0)
  w10 (detector << 8) | flags (bit0 = zero-span frame)
  w11 (peak_bin << 16) | (peak_level_0.01dB & 0xFFFF)
  w12 trigger timestamp: zero-span trigger bin * time step in ns (0 = none)
  w13 drops
  w14 zlib-compatible CRC32 of the bin payload
  w15 reserved (zero-span: time step per power sample in integer ns)
N x i16 little-endian bins in 0.01 dBFS (zero-span: power time samples)
```

## dBFS calibration

The PlutoSky AD9361 RX stream carries 12-bit ADC values (+-2048 = full scale)
in the 16-bit bus. The slot scales the DDC input x16 (saturating; the RX
pass-through stays raw and bit-exact) so the FFT/zero-span dBFS reference
(complex amplitude 32768) equals the true 12-bit ADC full scale. The daemon
additionally adds the window mean-square normalization in dB for spectrum
frames (Hann +4.26 dB, Hamming +4.01, Blackman +5.16, Nuttall +5.92) to both
bins and the header peak, matching the host libiio PSD normalization per bin;
zero-span frames carry no window and are unchanged. A coherent tone therefore
reads the same dBFS in `--source pl` and `--source iio` (within the PL's
0.01 dB log quantization and FFT rounding).

## Trace modes

`TRACE` (`0x054`) controls a per-bin max-hold trace in the PL. With b1 set the
slot writes `max(hold[k], current_frame[k])` into the spectrum bank and keeps
the maximum in a 4096x16 hold RAM; b0 clears the hold until the next frame
commit. The max is updated on every FFT frame, so a short burst that occurs
between the daemon's 30 fps reads is still present in the delivered frame
(`SAFFHOLD 1` / `SAFFHCLR` / `--pl-hold`). RMS/avg/min-hold/VBW and trigger
control remain host-side (the libiio path still offers zero-span/trigger too).

### Zero-span power trace

`ZSPAN` (`0x058`) switches the slot from the FFT engine to the `sa_zerospan`
engine, which accumulates `|I|^2 + |Q|^2` of the decimated DDC stream over
`2^deem` samples (`deem = 4..10`), converts the mean to 0.01 dBFS on the same
full-scale reference as the spectrum bins (digital reference: complex amplitude
32768 = 0 dBFS; the DDC scales the board's 12-bit ADC samples (+-2048 = full
scale) by x16 with saturation so this matches the true ADC full scale) and
writes 4096 power samples into the spectrum bank as one frame.
Each frame spans `4096 * 2^deem` decimated samples (273 ms at 960 kSPS with
`deem=6`); the frame header carries the time step in w15 and flags bit0; `STATUS[3]` tells the daemon/ host whether the committed frame is a zero-span trace (the daemon labels frames from this bit, not the live enable, because an in-flight FFT frame can commit after `ZSPAN` is written). The
max-hold path is bypassed while zero-span is active. Host tool:
`projects/vna-sa/tools/pl_zerospan.py --host 192.168.5.200 --center 1e9`
(enables `SAFFZS 1 <deem>`, reads one frame, reports peak/floor, pulse width,
period and duty, and disables zero-span). `PlSpectrumReader.set_zerospan()`
sends `SAFFZS <0|1> [deem]`.

Zero-span trigger: `TRIG_CFG` (`0x01C`) enables an edge detector on the power
trace (threshold in `[31:16]`, signed 0.01 dBFS; edge 0 rising / 1 falling).
The first crossing in a frame is latched into `TRIG_TS` (`0x050`, bin index,
`0xFFFFFFFF` if none); the daemon converts it to a trigger timestamp in ns and
sends it in header word 12. `PlSpectrumReader.set_trigger()` sends
`SAFFTRIG <0|1> <edge> <level_0.01db>` and `tools/pl_zerospan.py` accepts
`--trig-level-db -50 --trig-edge rise`.

## Wide spans and narrow RBW

* `--source pl` requests a span wider than `1.05 * fs_dec`: the host retunes
  the AD9361 LO across overlapping tiles (`step = 0.7 * fs_dec`, using the
  central `+-0.38 * fs_dec` of each frame to avoid the CIC edges), configures
  the daemon center per tile, reads matching frames and concatenates them.
  Each tile costs ~60 ms retune + a frame wait, so a 4 MHz span at DECIM=2^6 is
  7 tiles (~1 s per sweep).
* Narrow RBW comes from decimation: DECIM=2^6 gives 234.375 Hz (0.96 MHz
  span); DECIM=2^7 (R=128) gives 117.19 Hz over a 480 kHz span, satisfying the
  <=150 Hz target without changing the FFT size.
* The `sa_fft8k` profile builds the same slot RTL with `LOG2_N=13` (8192-pt FFT,
  window, hold RAM, zero-span frame length, and 8192-bin banks). The daemon
  reads `FFT_CFG[7:4]` at startup to learn the FFT size, so the same
  `sa_daemon` binary serves both builds: at DECIM=2^6 the RBW is 117.19 Hz
  over the 0.96 MHz span, and at DECIM=2^7 it is 58.59 Hz over 480 kHz. The
  16384-point variant does not fit the 128 KiB AXI window with one 32-bit word
  per bin and is not built.

## Software

### `sa_daemon` (`target/sa_daemon.c`)

Maps 128 KiB of `/dev/mem` at `0x43C00000`, validates MAGIC/VERSION, programs
CTRL/DECIM/FFT_CFG/FS_DEC/RBW/SPAN/CENTER, and streams frames to UDP
subscribers. It waits for a committed frame, discards a copy on any `SEQ`
change, counts rejected snapshots and retries the latest frame on the next
poll. The rejection count is logged separately from PL FIFO overflow events.
Run `make -C projects/fpga-platform/target test-snapshot` from the repository
root for an offline bank-switch and sequence-wrap test.

```
sa_daemon [-p udp_port] [-r fs_in_hz] [-d decim_log2]
          [-c center_hz] [-f fps] [-1]
```

* `-r` AD9361 RX sample rate (default 61.44 MSPS; matches `--pl-fs-in`).
* `-d` DDC decimation exponent (default 4).
* `-f` maximum frames per second on the wire (default 30). The PL commits
  ~937 frames/s at 3.84 MSPS; pacing skips frames, so a host that counts
  `seq` gaps as drops will see those skips (the hardware FIFO drop count is
  the authoritative loss metric).
* `-1` send one frame and exit (bench check).

Build and start it on a board with
`BOARD_IP=192.168.5.200 projects/fpga-platform/scripts/deploy-sa-daemon.sh`
(cross-compiles a static ARM binary, copies it to `/tmp`, restarts the daemon).

UDP commands: `SAFFSUB`, `SAFFSTOP`,
`SAFFCFG <center_hz> <span_hz> <decim_log2> <fs_in_hz>`,
`SAFFHOLD <0|1>` (PL max-hold trace), `SAFFHCLR` (clear it),
`SAFFZS <0|1> [deem]` (PL zero-span power trace) and
`SAFFTRIG <0|1> <edge> <level_0.01db>` (zero-span trigger).

### Host (`projects/vna-sa`)

```
./pluto_vna_sa.py --uri ip:192.168.5.200 --mode sa --source pl \
    --center-freq 1000000000 --span 1000000 --pl-fs-in 61440000 --pl-decim 4
```

The host sets the AD9361 LO when the center changes and pushes
`SAFFCFG` to the daemon. Frame center/span/RBW override the GUI's sweep
settings; markers, detectors, holds, measurements, limits and CSV export all
consume the same snapshot as the libiio path.

## Live status (2026-12-14)

Loaded on `192.168.5.200` via `load-fpga.sh --profile sa_fft`; `sdr-node-ctl`
reports `sa_fft`, MAGIC `0x44464531`, VERSION `0x0001000A` (build 2026-12-14,
post-route WNS `+0.025 ns`/WHS `+0.041 ns`, all constraints met). `sa_daemon -r
61440000 -d 6 -f 30` streams 4096-bin frames at ~234 FPS; `pl_peek` reports
`span=0.960 MHz rbw=234.375 Hz`. FIFO drops stop after the startup transients.
The span-edge rise is the analytic CIC droop correction (up to ~+15.6 dB at
Nyquist).

Calibrated build (2026-12-14, `0x0001000A`): the DDC scales the 12-bit ADC
stream x16 and the daemon adds the +4.26 dB Hann window normalization, so the
PL dBFS scale matches the libiio path: 1.0003 GHz CW (TX 30 dB atten + 30 dB
pad, RX gain 35 dB, 61.44 MSPS / DECIM=2^6) reads `1000.300230 MHz` at
`-10.28 dBFS` vs the libiio per-bin PSD `-9.85 dBFS` (0.43 dB) on the same
signal; the zero-span pulse run reads peak `-10.46 dBFS` / floor `-56.23 dBFS`
with the same 10.67 ms / 100.00 ms / 10.8% timing and a PL rising trigger at
`21.87 ms`. The integer-FFT output quantization floor sits at `-90.31 dBFS`
(1 LSB) in the new scale (`-86 dBFS` for Hann spectrum frames after the
+4.26 dB normalization), still above the true RX noise (~-114 dBFS per 234 Hz
bin) — use the libiio path for DANL-class measurements.

Earlier hardware acceptance runs (2026-12-14, initial
`0x00010006`/`0x00010008` builds, `.201 TX1 -> 30 dB pad -> .200 RX1`, TX
attenuation 30 dB, RX gain 35 dB, RX LO 1 GHz, 61.44 MSPS / DECIM=2^5; PL dBFS
figures are pre-calibration and read 28.34 dB low vs true dBFS, the OFDM row
also predates the calibration):

| Test | Result |
| --- | --- |
| 1.0003 GHz CW | PL peak `1000.299988 MHz` at `-39.2 dBFS`; host libiio FFT `1000.300039 MHz` (51 Hz agreement, RBW 468.75 vs 878.9 Hz) |
| Two-tone, 50 kHz spacing | peaks `1000.274716` / `1000.324792 MHz` (50.08 kHz, 80 Hz from command), levels `-44.4/-44.2 dBFS`, IMD `-70.6/-71.0 dBFS` |
| Noise floor | `-89.9 dBFS` in 468.75 Hz after fixing the fftshift/CIC-axis bug (quantization floor) |
| 10-minute run | 140,375 frames at 231 fps (DECIM=2^6), FIFO `DROPS` constant at 399 (0 new drops), STATUS alive throughout |
| OFDM burst capture (2.45 GHz, 10 MSPS, 24 Mbps) | PL stitched 12 MHz span (56,106 bins, 234 Hz): channel power -92.0 dBm, OBW 11.86 MHz; host libiio stitched 12 MHz: channel power -88.0 dBm, OBW 3.93 MHz (different RBW 234 vs 879 Hz and burst timing; informative, not a pass/fail match) |

Pulse max-hold run (pulse TX at 1.0003 GHz, 30 dB atten, TX stopped before the
read): with `SAFFHOLD 1` the frame still shows the burst at `1000.1998 MHz /
-29.27 dBFS` (floor `-79.4 dBFS`); `SAFFHCLR` returns the frame to the floor.
The clear is implemented as a 150 ms hold-off followed by re-enable so a full
frame overwrites the hold RAM (RTL `TRACE` clear also spans two frame commits).
A caveat from the same runs: the 1/N-scaled integer FFT has an output
quantization floor around `-90 dBFS`; with the terminated RX input the true
noise is below that, so noise-only frames show many exact-floor bins (the RX
noise is ~-103 dBFS per 234 Hz bin). With a signal present the floor is the
window/quantization floor (~-90 dBFS). Use the host libiio path for DANL-class
measurements.

`sa_fft8k` live run (2026-12-14): the calibrated build `0x0001000B` (post-route
WNS `+0.166 ns` / WHS `+0.014 ns`) was loaded and validated: the daemon reports
`PL FFT size 8192 (log2N=13)`. At 61.44 MSPS / DECIM=2^6 (960 kSPS) frames
carry 8192 bins, `rbw=117.1875 Hz`, span 0.96 MHz: 1.0003 GHz CW peaks at
`1000.300234 MHz` (`-10.72 dBFS`, matching the libiio reference ~`-9.9 dBFS`),
two-tone 50 kHz spacing reads `50.039 kHz` (427 bins vs 426.67 ideal, i.e.
one-bin quantization) at `-15.9/-16.2 dBFS`. The earlier `0x00010009` build
(pre-calibration dBFS) measured the same frequencies and `58.5938 Hz` RBW at
DECIM=2^7 (480 kHz span, CW `1000.100312 MHz`).

PL zero-span live run (2026-12-14, `.201 TX1 -> 30 dB pad -> .200 RX1`,
TX pulse 10 ms width / 100 ms period at 1.0003 GHz, RX gain 35 dB, 61.44 MSPS
/ DECIM=2^6): with `deem=8` (3750 power samples/s, 1.092 s trace)
`tools/pl_zerospan.py` reports 11 pulses, width `10.67 ms` (nominal 10 ms;
one 0.267 ms integration bin + -10 dB threshold), period `100.00 ms`, duty
`10.7%`, peak `-34.2 dBFS`, floor `-80.3 dBFS` (pre-calibration); `deem=6` (273 ms trace) shows
the same 100 ms cadence. The PL trigger was checked in the same run: with
`--trig-level-db -50` the rise edge latches the first bin above -50 dBFS
(0.80 ms in one frame) and the fall edge the first bin below it (27.20 ms),
matching the captured trace in both cases. The status bit `STATUS[3]` marks committed zero-span
frames so the daemon never labels an in-flight FFT frame as a time trace. The
terminal tools (`pl_peek.py`, `pl_zerospan.py`) prime the RX IIO buffer
themselves when no other `--source pl` client holds it.

The rebuilt 4096-bin bitstream (`0x00010008`, pre-calibration, same RTL parameterized for
`LOG2_N` with `FFT_CFG[7:4]` N readback) was re-verified live: daemon reports
`PL FFT size 4096 (log2N=12)`; CW 1.0003 GHz reads `1000.300234 MHz`
(`-38.63 dBFS`) and the 50 kHz two-tone reads `49.922 kHz` (213 bins of
234.375 Hz, one-bin quantization; the earlier 50.08 kHz bias came from the
integer RBW header field and is fixed by the parser's exact `fs_dec/N`
spacing). `sa_fft8k` was subsequently loaded, tested, and the board restored
to `sa_fft` (4096).

Calibrated OFDM bench check (2026-12-14, `.201` `ofdm_phy` file-transfer TX at
10 MSPS/24 Mbps, 2.45 GHz, `.201 TX1 -> 30 dB pad -> .200 RX1`, RX gain 35 dB):
with a 20 MHz stitched span (30 tiles, 234 Hz RBW) the PL measures channel
power `-44.50 dBm` / OBW `8.25 MHz` vs the libiio stitched path `-42.32 dBm` /
`6.90 MHz`; with a 70 MHz span (104 tiles) the 16.6 MHz channel power agrees to
`0.88 dB` (`-46.42` vs `-45.54 dBm`). The PL out-of-band floor (`~-119 dBm`
per 234 Hz bin, plus CIC-droop-corrected tile edges) limits ACPR: PL
`-18.4 dBc` (adjacent `-64.8 dBm`) vs libiio `-34.7 dBc` (`-80.2 dBm`), and
inflates the wide-span OBW (`52.5` vs `4.65 MHz`); the 10 MSPS OFDM waveform
occupies ~8 MHz (main lobe within +-4 MHz, matching the 20 MHz-span OBW).
ACPR/DANL-class work needs a higher-dynamic-range FFT or the libiio path.

The first live runs exposed and fixed two daemon bugs: the PL engine delivers
natural-order FFT bins, so the daemon now rotates them into fftshift order to
match the wire contract, and the CIC droop correction is applied on the
rotated (true frequency) axis.

## Verification

```
projects/fpga-platform/tests/sim/run-sim-sa.sh
```

Gates (xsim, `tests/sim/tb_user_slot_sa_fft.sv`):

| Gate | Check |
| --- | --- |
| TC-SA-01 | MAGIC/VERSION/CTRL/DECIM/FFT_CFG resets, l_clk alive, RO immunity |
| TC-SA-02 | 1024-sample RX pass-through bit-exact |
| TC-SA-03 | 960 kHz complex tone -> peak bin 256, -18.49 dBFS (theory -18.44), far bin at the -327.68 dBFS floor, banked buffer readback |
| TC-SA-04 | `l_clk` stopped: AXI stays responsive, watchdog reports dead, recovers on restart |
| TC-SA-05 | Rectangular window (Hann +6 dB): -12.46 dBFS, bank ping-pong flips |
| TC-SA-06 | Max-hold: held bin 256 survives a silent frame; clear returns it to the floor |
| TC-SA-07 | Zero-span: DC input amplitude 8000 with `deem=4` reads `-12.25 dBFS` (theory `-12.26`), frame commits, `STATUS[3]=1`; `TRIG_CFG` at -50 dBFS rising latches `TRIG_TS` at the first bin above the level |
| TC-SA-08 | `sa_fft8k` 8192-pt tone: `FFT_CFG[7:4]` reads 13, peak bin 512 at `-18.48 dBFS` (Hann), bank readback matches, far bin at the floor |

Expected output: `PASS: TC-SA-01..07 ALL GATES PASSED` and
`PASS: TC-SA-08 8192-point FFT`.

## Limits

* The PL cannot reproduce tinySA's analog preselector, step attenuator, analog
  RBW filters or 120 dB log detector. Blocking/IMD dynamic range therefore
  needs an external front-end board; this slot delivers the deterministic
  processing core and an explicit dBFS calibration.
* 4096 points only in this build. `FFT_CFG[7:4]` is reserved for a future
  8192/16384 build (the engine is parameterized on `LOG2_N`; the spectrum banks
  already hold 8192 words, i.e. 8192 bins).
* 2R2T spectrum and LO-step stitching for spans wider than the AD9361 sample
  rate are future phases; use the libiio stitched path for those spans today.
* Absolute dBm accuracy depends on the AD9361 gain/calibration offset in the
  host (`--cal-offset`, RX gain). Bins are dBFS with the CIC droop corrected.
