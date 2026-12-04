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
```
