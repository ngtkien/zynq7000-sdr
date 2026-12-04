# Bench & packaging scripts

Active launchers (all wrapped by [`../ofdm-link`](../ofdm-link) and `../Makefile`):

### QPSK Single-Carrier Demos (GNU Radio, vendor FPGA)

- `run-qpsk-file-transfer.sh` — auto-detect Hyprland / Wayland / X11 and run QPSK file-transfer TX+RX
- `run-qpsk-file-transfer-ws9.sh` — same, pinned to Hyprland workspace 9
- `run-qpsk-live-video-rx.sh` — QPSK live-video RX (start first; Mac or Linux)
- `run-qpsk-live-video-tx.sh` — QPSK live-video TX on this PC (default 30 s)
- `run-qpsk-live-video-ws9.sh` — one-host Hyprland QPSK RX+TX for ~30 s
- `package-qpsk-file-transfer.sh` — build a portable QPSK file-transfer tarball for another Linux PC
- `package-qpsk-live-video-host.sh` — self-contained QPSK live-video kit tarball (+ DEMO-KIT docs)
- `package-qpsk-live-video-bundle.sh` — full deliverable under repo `output/` (SD/BOOT/kernel/docs/host/evidence)
- `capture-and-package-qpsk-video.sh` — try fresh RF sample then rebuild sendable `output/*.tar.gz`
- `capture-qpsk-video-gui.sh` — GUI-env wrapper for `capture-and-package-qpsk-video.sh`

### 802.11a/g OFDM OTA Demos (`ofdm_phy` v3.2 FPGA + Host PHY)

- `run-ofdm-ota-demo.sh` — automated 2-board 802.11a OFDM suite (multi-rate benchmark, >=256 KB SHA-256 file transfer, 720p MJPEG video, or `--gui`)
- `run-ofdm-ota-file-transfer.sh` — 2-board 802.11a OFDM OTA file transfer (`>= 256 KB`, SHA-256 verified)
- `run-ofdm-ota-live-video-rx.sh` — 802.11a OFDM 720p live-video RX (`--headless` or PyQt5 GUI)
- `run-ofdm-ota-live-video-tx.sh` — 802.11a OFDM 720p live-video TX

### Shared Helpers

- `lib/bench-env.sh` — shared `bench.env` loader (does not override explicit env vars)
- `lib/linux-gui-env.sh` — shared session/Qt detection (Linux + macOS)

See `../rf-demos/qpsk-file-transfer/README.md`, `../rf-demos/qpsk-live-video/DEMO-KIT.md`,
`../rf-demos/qpsk-live-video/README.md`, `../rf-demos/ofdm-ota/README.md`, and `../docs/live-video-streaming-demo.md`.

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
