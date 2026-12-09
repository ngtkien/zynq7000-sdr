# Two-Board Hybrid FPGA+Host IEEE 802.11a OFDM OTA Link (`ofdm_phy` v3.2)

End-to-end real-RF IEEE 802.11a/g burst OFDM link running across two PlutoSky
7020 boards (`192.168.5.201` TX -> `192.168.5.200` RX via `bench-env.sh`) using the `ofdm_phy` v3.2
FPGA slot (`@0x43C00000`, `VERSION = 0x00030002`) for hardware STF/LTS packet
synchronization, 20-bit BAM CFO estimation/derotation, idle-noise gating, and
`0x07A5` 4-word frame tagging, paired with a zero-dependency C99 + NumPy host
PHY decoder.

## Files

- `ofdm_codec_c.c` — C99 inner PHY codec (lazily compiled via `gcc -O3 -std=c99 -shared -fPIC -pthread` into `$XDG_CACHE_HOME/ofdm-ota/ofdm_codec_c_<hash>.so` with mode `0700`): 64-pt radix-2 FFT, LTF EQ, 4-pilot CPE & phase-slope tracking, CSI-weighted max-log soft-LLR demapper (BPSK..64-QAM), AVX2-accelerated 64-state soft Viterbi decoder, self-sync descrambler, and IEEE CRC-32 FCS.
- `ofdm_phy_host.py` — NumPy/ctypes host PHY covering all 8 IEEE 802.11a rates (`6, 9, 12, 18, 24, 36, 48, 54` Mbps) and AD9361 `[15:4]` DAC packing.
- `iio_burst_link.py` — `ctypes` driver against `libiio.so` (`cf-ad9361-dds-core-lpc` TX, `cf-ad9361-lpc` RX, ch0 I+Q only = 4 B/sample), CSR configuration (`CTRL=0x84`, `OFDM_CTRL=0x17`, `OFDM_FRAME_CFG`), `0x07A5` stream tag parser, EOF/20 Hz DMA flush beacons, and multi-rate OTA benchmark (`--benchmark`).
- `ofdm_file_transfer.py` — Chunked (`OFTA`, 1200B PSDU) OTA file transfer (>= 256 KB) with carousel repeat and full SHA-256 verification.
- `ofdm_live_video.py` — HD 1280x720 MJPEG streaming (`OVID`, 1200B PSDU + GF(256) Cauchy MDS erasure FEC, Q=80, >= 12 fps) over 18/24 Mbps OFDM with `--headless` metrics/PNG capture and a PyQt5 live video + constellation GUI.
- `ofdm_long_range_video.py` — 1 km+ narrowband 720p H.264 / H.265 streaming (`OLRV`, `6 x 188 = 1,128 B` MPEG-TS + GF(256) Cauchy `K=6, M=3` erasure FEC) pairing standalone `.201` (`ofdm_trx_siso` + Polar CORDIC CFR) -> `.200` (`ofdm_rx_mimo` noise-whitened `1x2 MRC` + weak-signal `pwr_floor=16`) at `2.5 / 5.0 MSPS` over `pluto_ofdm_rx_daemon --tcp-listen 9901` (with an optional passive 4-channel 2R2T `cf-ad9361-lpc` I/Q + `C1..C4` constellation probe in GUI mode; report: [long-range-video-1km.md](../../reports/rf-demos/long-range-video-1km.md)).
- `ofdm_lr_stage_ui.py` — 8-stage (`S1..S8`) PyQt5 inspector GUI for `ofdm_long_range_video.py` featuring a clickable `PipelineRibbon`, 7 tabs (`Live 720p & Mini Constellations/I-Q Overview`, `C1-C4 RX PHY Constellations`, `RF Baseband I/Q & 512-pt Spectrum + LTF |H[k]|`, `S1-S2 Codec & OLRV GF(256)`, `S3 FPGA TX, Polar CFR & TX I/Q`, `S5-S6 2R2T MRC & OFDM PHY`, `S7 GF(256) Reassembler & FPGA CSR`), custom QPainter scopes, packet anatomy bar, chunk erasure grid, recent-blocks table, and non-blocking Start/Stop RF controls.

## Quick usage

```bash
# 1. Verify host 8-rate PHY & <0.3 ms decode benchmark
python3 projects/ofdm-link/rf-demos/ofdm-ota/ofdm_phy_host.py

# 2. Run full automated 2-board OTA suite (.201 TX -> .200 RX @ 10 MSPS)
./projects/ofdm-link/scripts/run-ofdm-ota-demo.sh

# 3. Launch live 720p GUI (2-board single-host)
./projects/ofdm-link/scripts/run-ofdm-ota-demo.sh --gui

# 4. Run >= 256 KB OTA file transfer (.201 TX -> .200 RX)
./projects/ofdm-link/scripts/run-ofdm-ota-file-transfer.sh

# 5. Separate TX / RX 720p video terminals
./projects/ofdm-link/scripts/run-ofdm-ota-live-video-tx.sh
./projects/ofdm-link/scripts/run-ofdm-ota-live-video-rx.sh

# 6. 1 km narrowband H.264/H.265 1x2 MRC live video (.201 ofdm_trx_siso -> .200 ofdm_rx_mimo)
# Opens PyQt5 GUI automatically on local Wayland/X11 desktop (including inside tmux) and stays open until closed
./projects/ofdm-link/ofdm-link ofdm-lr-video --codec h264 --sample-rate 5000000
./projects/ofdm-link/ofdm-link ofdm-lr-video-headless --codec h265 --sample-rate 2500000 --tx-atten 45 --rx-gain 58 --duration 12

# 7. Split 2-terminal RX / TX (opens GUI on desktop; pass --headless or --ansi-video for remote SSH CLI)
./projects/ofdm-link/ofdm-link ofdm-lr-video-rx --sample-rate 5000000
./projects/ofdm-link/ofdm-link ofdm-lr-video-tx --codec h264 --sample-rate 5000000 --tx-atten 35
./projects/ofdm-link/ofdm-link ofdm-lr-video-rx --sample-rate 5000000 --ansi-video  # SSH terminal ASCII/ANSI video
```
