# M-D3-LR — 1 km Long-Range Narrowband 720p H.264/H.265 Video over `ofdm_trx_siso` + `ofdm_rx_mimo`

**Date:** 2026-12-05 · **Status:** done · **Workstream:** D  
**Location:** `reports/rf-demos/long-range-video-1km.md`

## Goal

Demonstrate an asymmetric long-range 720p live video link across the two PlutoSky 7020 boards (`192.168.5.201` TX -> `192.168.5.200` RX) without rebuilding any FPGA bitstream, reaching calibrated `>= 100 dB` RF path loss (`1.0 km` FSPL at `2.495 GHz`) and primary-antenna deep-fade recovery.

## What was done

1. **Standalone C99 daemons upgraded (`rf-demos/standalone-node/`):**
   - Added `OFDM_PROFILE_{DFE,SISO,MIMO}` guards in `ofdm_standalone_common.h` and enforced `(VERSION & 0xFF) == 0x02` in `pluto_ofdm_tx_daemon.c` so hardware TX cleanly rejects MIMO RX images (`0x00050103`).
   - Added `--tcp-listen <[ip:]port>` (`uint16_be + psdu` framing) and `0xA0..0xA8` MIMO telemetry JSON reporting to `pluto_ofdm_rx_daemon.c`, enabling outbound host->board TCP reception without modifying host `/etc/nftables.conf`.
   - Set `SO_RCVBUF = 1 MiB` on `pluto_ofdm_tx_daemon --udp-listen`.
2. **Narrowband H.264/H.265 + GF(256) video transport (`rf-demos/ofdm-ota/ofdm_long_range_video.py`):**
   - Replaced bandwidth-heavy MJPEG (`3-4.5 Mbps`) with low-latency `ffmpeg` MPEG-TS **H.264** (`500 kbps`) and **H.265/HEVC** (`350 kbps`), sliced into `6 x 188 = 1,128 B` `OLRV` chunks (`1,148 B` UDP payload / `1,152 B` PSDU) protected by `K=6, M=3` GF(256) Cauchy MDS erasure FEC.
   - Paired `.201` (`ofdm_trx_siso` `0x00050002`, `DAC_DDS_SEL=2`, Polar CORDIC CFR `CTRL=0x00000289`, `TX_CLIP_THRESH=0x00004800`) with `.200` (`ofdm_rx_mimo` `0x00050103`, `1x2 MRC`, weak-signal `0x54` `pwr_floor=16`, `+-100 ppm` SFO tracking).
   - Configured AD9361 (`filter_fir_en=False`) for `5.0 MSPS` (`QPSK 1/2` = `3.0 Mbps` effective PHY, `+6.02 dB` BW sensitivity, `3.2 us` CP) and `2.5 MSPS` (`1.5 Mbps` effective PHY, `+9.03 dB` BW sensitivity, `6.4 us` CP), plus idle `RX1`/`RX2` noise-floor whitening.
   - Wired `./projects/ofdm-link/ofdm-link ofdm-lr-video` and `ofdm-lr-video-headless`.

## Evidence

Measured bench calibration: direct air loss between `.201` and `.200` at `2.495 GHz` is `~65 dB`. Adding `tx_atten_db = 35..45 dB` sets total path loss to `~100..110 dB` (`1.0 km` to `> 2.5 km` Free-Space Path Loss at `2.495 GHz`).

1. **Live Test 1 — 1 km Nominal 720p H.264 (`5.0 MSPS`, `QPSK 1/2`, `tx_atten=35 dB`, `rx_gain=55 dB`, Polar CFR ON, `1x2 MRC` ON):**
   - Output: `output/fpga-platform/hw-logs/lr_video_1km_5msps_h264.{json,png}`
   - `lsig_cnt = 1287`, `fcs_ok_cnt = 1270`, `fcs_bad_cnt = 17` (`1.32%` RF PER), `tcp_sent = 1270`, `tcp_errors = 0`.
   - GF(256) FEC: `blocks_ok = 143`, `blocks_fec_recovered = 10` (`11` chunks recovered), `blocks_dropped = 0`.
   - Decoded video: **`186` frames (`15.12 fps` live, `1280x720` PNG verified `std=122.61`)**, `mrc_gain_db = +2.20 dB`, `tx_clip_cnt = 39330`, `sfo_ppm_est = -8.34 ppm`.
2. **Live Test 2A vs 2B — Weak-Signal Edge (`2.5 MSPS`, `720p` H.265 `350 kbps`, `tx_atten=45 dB` [`~110 dB` path loss], `rx0_gain=58 dB`, noise-whitened `rx1_gain=42.0-46.75 dB`):**
   - **2A (`SISO`, FEC OFF):** `fcs_ok = 535/592` (`57` bad), `blocks_ok = 52`, `blocks_dropped = 49` -> **`0` decoded frames** (`lr_video_edge_2p5msps_h265_siso_nofec.json`).
   - **2B (`1x2 Whitened MRC + K=6, M=3 FEC`):** `fcs_ok = 778/885`, **`blocks_ok = 98` (`50` blocks / `78` chunks FEC-recovered)**, `blocks_dropped = 3` -> **`121` decoded `720p` H.265 frames (`11.74 fps` live, PNG `std=120.68`)** (`lr_video_edge_2p5msps_h265_mrc.{json,png}`).
3. **Live Test 2C — Primary-Antenna Deep-Fade Survival (`2.5 MSPS`, `720p` H.265, `tx_atten=28 dB`, `rx0_fade_db=55 dB` [`rx0=3.0 dB`, whitened `rx1=46.25 dB`]):**
   - **`SISO` (`lr_video_fade_2p5msps_h265_siso.json`):** `fcs_ok = 19`, `blocks_ok = 0` -> **`0` decoded frames**.
   - **`1x2 Whitened MRC` (`lr_video_fade_2p5msps_h265_mrc.json`):** `fcs_ok = 765/765` (`0` bad, `mrc_gain_db = +24.08 dB`), `blocks_ok = 85/85` -> **`126` decoded `720p` H.265 frames (`14.99 fps` live)**.

## Acceptance gate result

| Gate | Expected | Actual | Pass? |
|---|---|---|---|
| Offline daemon & `ofdm-ota` suites | All PASS, `0` warnings | `test_standalone_daemon.py` `13/13`, `test_ofdm_ota.py` `23/23` | Pass |
| Live Test 1 (`5 MSPS` H.264 1 km FSPL) | `>= 120` frames, `mrc > 1 dB`, `tx_clip_cnt > 0` | `186` frames (`15.12 fps`), `+2.20 dB`, `39,330` clips | Pass |
| Live Test 2A/2B (`2.5 MSPS` H.265 edge) | `1x2 MRC + FEC` beats `SISO` without FEC | `0` frames -> `121` frames (`50` blocks FEC-recovered) | Pass |
| Live Test 2C (`55 dB` `RX1A` deep fade) | `SISO` fails, `1x2 MRC` recovers full video | `SISO` `0` frames (`19/765` pkts) -> `MRC` `126` frames (`765/765` pkts) | Pass |

## Deviations / surprises

- With zero TX signal on `.200`, `RX2A` (`ch1`, `-95.25 dBm` idle RSSI) exhibited `+11.2..+15.9 dB` higher ambient noise than `RX1A` (`ch0`, `-101.75 dBm`). With equal manual gains, unweighted-noise MRC `(conj(h0)*y0 + conj(h1)*y1)/(|h0|^2+|h1|^2)` amplified `ch1` excess noise at weak SNR (`45 dB`: `15/25` vs SISO `21/25`). Adding automatic idle `rx1` noise-floor whitening in software (`rx1_gain_db = rx0_gain_db - 10*log10(rx1_idle/rx0_idle)`) equalized the digital noise variance (`~1:1`) with zero RTL edits and restored full `1x2` ML-MRC + deep-fade failover behavior.

## Next

- Outdoor field trial at true `1 km / 5 km` range using external TX PA (protected by `dfe_tx_cfr_ramp` Polar CFR) and external RX LNA + dual sector/directional antennas (`ofdm_rx_mimo`).
