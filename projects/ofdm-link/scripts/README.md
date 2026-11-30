# Bench bring-up scripts (M-B0 / M-D0)

## GNU Radio file-transfer (vendor firmware, portable)

- `run-file-transfer.sh` — auto-detect Hyprland / Wayland / X11 and run TX+RX
- `run-file-transfer-ws9.sh` — same, pinned to Hyprland workspace 9
- `package-file-transfer-demo.sh` — build a tarball for another Linux PC
- `run-live-video-rx.sh` — live-video RX (start first; Mac or Linux)
- `run-live-video-tx.sh` — live-video TX on this PC (default 30 s)
- `run-live-video-ws9.sh` — one-host Hyprland RX+TX for ~30 s
- `lib/linux-gui-env.sh` — shared session/Qt detection (Linux + macOS)

See `../gnuradio/file-transfer/README.md` and `../gnuradio/live-video/README.md`.

---

These scripts prepare and verify the two-PlutoSky openwifi bench link.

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
