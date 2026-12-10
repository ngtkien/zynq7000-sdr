# Bench TX / RX launchers

All file and video transfer launchers are split strictly into TX and RX scripts (all wrapped by [`../ofdm-link`](../ofdm-link) and [`../Makefile`](../Makefile)):

### QPSK Single-Carrier Transfers (GNU Radio, vendor/bypass FPGA)

- `run-qpsk-file-transfer-rx.sh` / `run-qpsk-file-transfer-tx.sh` — QPSK file transfer (RX first, then TX)
- `run-qpsk-live-video-rx.sh` / `run-qpsk-live-video-tx.sh` — QPSK 360p live video (RX first on Mac/Linux, then TX)

### 802.11a/g OFDM OTA Transfers (`ofdm_phy` / `ofdm_trx_siso` / `ofdm_rx_mimo`)

- `run-ofdm-ota-file-transfer-rx.sh` / `run-ofdm-ota-file-transfer-tx.sh` — 802.11a OFDM OTA file transfer (`>= 256 KB`, SHA-256 verified)
- `run-ofdm-ota-live-video-rx.sh` / `run-ofdm-ota-live-video-tx.sh` — 802.11a OFDM 720p MJPEG live video (`--headless` or PyQt5 GUI)
- `run-ofdm-ota-lr-video-rx.sh` / `run-ofdm-ota-lr-video-tx.sh` — 1 km narrowband H.264/H.265 `1x2 MRC` live video with 8-stage `S1..S8` / `C1..C4` / I-Q GUI (or `--headless` / `--ansi-video`)

### Shared Helpers

- `lib/bench-env.sh` — shared `bench.env` loader (does not override explicit env vars)
- `lib/linux-gui-env.sh` — shared session/Qt detection (Linux + macOS)

See `../rf-demos/qpsk-file-transfer/README.md`, `../rf-demos/qpsk-live-video/DEMO-KIT.md`,
`../rf-demos/qpsk-live-video/README.md`, `../rf-demos/ofdm-ota/README.md`, and `../rf-demos/qpsk-live-video/live-video-streaming-demo.md`.

---

## Blocked / legacy openwifi bench scripts

The legacy openwifi `sdr0` bench scripts (`ap-setup.sh`, `sta-setup.sh`, and
`bench-test.sh`) live in [`../legacy/openwifi-bench/`](../legacy/openwifi-bench/).
Openwifi is blocked on `clg400` hardware (see [`../legacy/README.md`](../legacy/README.md));
the duplicate compatibility symlinks in `scripts/` have been removed.

## Topology

```
host ---(mgmt net, vendor eth0 / usb)---> board A (AP)  sdr0 192.168.13.1
host ---(mgmt net)---------------------> board B (STA) sdr0 192.168.13.2
                                          \_________ bench link: ssid plutosky-bench, ch36 (5.18 GHz) _________/
```

## Procedure (after both boards boot the openwifi SD image)

1. Copy scripts to both boards (scp). Note the buildroot images default the
   management eth0 to 192.168.10.122/24 — change one board before connecting
   both to the same LAN, or use USB-serial for initial config.
2. Board A: `sh ap-setup.sh` — hostapd on sdr0, 192.168.13.1, no encryption
   (bench link; add wpa2 later for over-the-air security).
3. Board A: `iperf3 -s -D` and `/tmp/imgrx --port 5000 --outdir /tmp/rx` for D0.
4. Board B: `sh sta-setup.sh` — open (unencrypted) association via iw.
5. Host: `sh bench-test.sh <sta_mgmt_ip>` — association, ping, iperf3, and the
   image-transfer reference commands.

## Notes

- `wgd.sh` runs at boot on the buildroot image and renames the openwifi
  interface to `sdr0`; scripts fall back to invoking it if the interface is
  missing.
- channel 36 / hw_mode=a is the openwifi default test configuration
  (hostapd-openwifi-11ag.conf). basic rate 6 Mbps keeps the link robust at
  range; rate adaptation is handled by mac80211 minstrel.
- The bench link is intentionally unencrypted for instrumentation simplicity.
  WPA2 (wpa_supplicant/hostapd password) is a drop-in config change later.
