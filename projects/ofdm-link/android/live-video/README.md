# PlutoSky Live-Video TX (Galaxy S23 Ultra / Android)

Standalone Android camera transmitter for the PlutoSky 7020 (`XC7Z020 clg400` / R1, vendor firmware `v0.38`) QPSK live-video link.
The phone captures CameraX frames, encodes adaptive JPEGs (<= 10 kB at 8 fps),
frames Version-1 796-byte wire packets, modulates differential QPSK + 45-tap RRC
at 2.048 MSPS, and drives the PlutoSky AD9361 directly — **no TX host PC required**.

## Transports

- **USB-C OTG** (default): connects directly to the PlutoSky USB OTG/DATA port via
  Android `UsbManager` (`IIOUSBD` bulk pipes, VID `0x0456` / PID `0xB673`), with
  automatic fallback to `usb0` TCP `192.168.2.1:30431` (configurable and persisted
  in the UI) if the phone brings up USB Ethernet.
- **IP / Wi-Fi**: connects directly to `iiod` TCP port **30431** on the PlutoSky TX board
  (default `192.168.5.201`, configurable and persisted in the UI).

## Build & Install

```bash
cd projects/ofdm-link/android/live-video
./gradlew testDebugUnitTest assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

## Usage

1. Start the RX receiver on your Mac or Linux PC first:
   ```bash
   ./projects/ofdm-link/scripts/run-qpsk-live-video-rx.sh --rx-uri ip:192.168.5.200 --rx-gain 35
   ```
2. On the S23 Ultra, open **PlutoSky Live Video TX**:
   - Choose **USB-C OTG** (plug PlutoSky USB OTG/DATA port into the phone; USB fallback IP defaults to `192.168.2.1`) or **IP / Wi-Fi** (TX board IP defaults to `192.168.5.201`; host PC RX defaults to `192.168.5.200`).
   - Adjust frequency (default `2450.0` MHz) and **TX Atten** slider (default `10 dB`, live-adjustable while streaming).
   - Tap **Start TX** and accept the USB permission prompt if using OTG.
