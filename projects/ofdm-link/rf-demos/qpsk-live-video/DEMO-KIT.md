# Standalone demo kit — PlutoSky live JPEG video (QPSK)

This folder (or a tarball built from it) is a **self-contained RF demo**.
You do **not** need the rest of the `ofdm-link` / openwifi / Octave tree to
understand or run it.

| | |
|---|---|
| **Goal** | Stream JPEG video over the air between two PlutoSky boards |
| **Transport** | Differential QPSK + custom Version-1 wire packets (not Wi-Fi) |
| **Where DSP runs** | **Host PCs only** (GNU Radio). Board FPGA does **not** run QPSK/JPEG |

---

## 1. Who runs what (OS / FPGA / RF)

Read this table first — it is the whole architecture.

| Layer | Exact thing in this demo | Role |
|---|---|---|
| **TX host OS** | Linux desktop (tested: Arch/CachyOS + Hyprland/Wayland; any Linux with the deps below works) | Capture/encode JPEG, QPSK modulate, push I/Q to the TX board over Ethernet |
| **RX host OS** | macOS **or** Linux | Pull I/Q from the RX board, demodulate, deframe, show Qt video window |
| **Board product** | **PlutoSky 7020** (original) — Zynq package **clg400** | Two identical units: one TX, one RX |
| **SoC** | Xilinx **Zynq-7020** (`XC7Z020`) | PS = ARM Linux; PL = vendor FPGA fabric |
| **RF transceiver** | **AD9361** on the PlutoSky | DAC/ADC + RF up/down-conversion @ 2.45 GHz |
| **Board OS (PS)** | Vendor firmware **`v0.38`** (ADI-style Pluto Linux) | Exposes libiio over Ethernet; **not** openwifi, **not** OpenWrt, **not** our PetaLinux image |
| **FPGA bitstream (PL)** | **Vendor** PlutoSky/PlutoSDR image shipped with `v0.38` | AD9361 interface + DMA only. **No** openwifi OFDM MAC/PHY in the fabric |
| **Host ↔ board link** | Gigabit Ethernet + **libiio** (`ip:192.168.5.x`) | Streams complex baseband I/Q; this is **not** the video network path |
| **Air link** | Antennas TX1 ↔ RX1 | The actual video-carrying RF path |

### Explicit non-goals (do not confuse with other project paths)

| Not used here | Why |
|---|---|
| openwifi bitstream / Buildroot | Upstream openwifi targets PlutoSky **R2 / clg484**; these boards are **clg400** |
| 802.11 / Wi-Fi frames | This demo is continuous differential QPSK + a custom JPEG unit protocol |
| Octave / `refdec` / `app/VID1` | Those are other workstreams in the parent repo |
| Camera required | Default source is a looped **MP4** via `ffmpeg` (or software test pattern) |

```text
 ┌──────────────────────┐         Ethernet/libiio        ┌──────────────────────┐
 │ TX HOST (Linux)      │◄──────────────────────────────►│ PlutoSky TX          │
 │  OS: Linux           │   I/Q samples @ 2.048 Msps     │  PS: vendor Linux    │
 │  App: GNU Radio      │                                │       v0.38          │
 │  DSP: JPEG+QPSK      │                                │  PL: vendor FPGA     │
 └──────────────────────┘                                │  RF: AD9361 → TX1   │
                                                         └──────────┬───────────┘
                                                                    ╎ RF 2.45 GHz
                                                         ┌──────────▼───────────┐
 ┌──────────────────────┐         Ethernet/libiio        │ PlutoSky RX          │
 │ RX HOST (Mac/Linux)  │◄──────────────────────────────►│  PS: vendor Linux    │
 │  OS: macOS or Linux  │   I/Q samples @ 2.048 Msps     │       v0.38          │
 │  App: GNU Radio      │                                │  PL: vendor FPGA     │
 │  DSP: demod+JPEG UI  │                                │  RF: RX1 → AD9361   │
 └──────────────────────┘                                └──────────────────────┘
```

**One-line summary:** video DSP lives on the PCs; each board is a networked
AD9361 front-end running stock vendor firmware.

---

## 2. Software dependencies (hosts only)

### Both hosts

- Python 3
- GNU Radio **3.10+** with **gr-iio** / `gnuradio.iio`
- **PyQt5**
- **libiio** (`iio_info` CLI)

### TX host only (Linux)

- **ffmpeg** (for `--source-mode file` / MP4)
- Graphical session for Qt (Wayland or X11)

### RX host

- Graphical session for the video window  
- On **macOS**: leave `QT_QPA_PLATFORM` unset (Cocoa). Do not export `wayland`.

Boards need **no** extra packages: vendor `v0.38` already serves IIO.

---

## 3. Hardware checklist

- [ ] 2× PlutoSky 7020, vendor firmware **v0.38** on both
- [ ] Ethernet to both boards; bench IPs (example): TX `192.168.5.201`, RX `192.168.5.200`
- [ ] Antennas (or cabled RF) on **TX1** and **RX1**
- [ ] Confirm: `iio_info -u ip:<addr> | grep -E 'fw_version|ad9361'`

IPs are **not** persistent across power cycles. Over serial
(`/dev/serial/by-path/…`, not `ttyUSB*`):

```sh
ip addr add 192.168.5.201/24 dev eth0   # TX board
ip addr add 192.168.5.200/24 dev eth0   # RX board
```

---

## 4. Default RF / video settings

| Parameter | Value |
|---|---|
| Frequency | 2.45 GHz |
| Bit rate | 1.024 Mbit/s (QPSK 512 ksym/s, 4 samp/sym → 2.048 Msps) |
| TX attenuation | 10 dB |
| RX gain | 35 dB |
| Video | 640×360 @ 8 fps, JPEG quality ~65, max 10 kB/frame |
| Demo duration | TX streams **30 s** then stops |

---

## 5. How to run (split PC)

**Always start RX first.**

```bash
# Mac / Linux RX
cd RX   # or: projects/ofdm-link/rf-demos/qpsk-live-video/RX inside the monorepo
python3 video_rx.py --rx-uri ip:192.168.5.200
```

```bash
# Linux TX (needs display + ffmpeg for MP4)
./scripts/run-qpsk-live-video-tx.sh --duration 30 --video-file samples/sample.mp4
# packaged layout may use:  ./run-tx.sh --duration 30
```

Expect TX alert **send video done done** after 30 s. Stop RX with Ctrl-C when finished.

For `--source-mode net` (TCP JPEG input to the host TX), `video_tx.py` binds to `127.0.0.1:4701` by default. Pass `--android-bind <host-ip>` (or `0.0.0.0` explicitly) and `--android-token <secret>` (env `VIDEO_NET_BIND` / `VIDEO_NET_TOKEN`) when accepting remote connections; when a token is set, the sender must transmit the exact UTF-8 token bytes first, followed by `[4-byte !I length][JPEG bytes]` frames.

Datapath detail (framing, CRC, demod chain): see `docs/live-video-datapath.md`
in the monorepo, or the copy shipped inside the tarball as `DATAPATH.md`.

---

## 6. Package boundary (what to copy if you split this out)

Minimum files for a portable kit:

```text
live-video-demo/
  DEMO-KIT.md                 ← this file (start here)
  DATAPATH.md                 ← optional but recommended
  qpsk_video_common.py        ← shared wire protocol, I/O workers, Qt bridge
  stage_monitor.py            ← GNU Radio probes & stage-inspector widgets
  TX/
    video_tx.py
    video_source_block.py
  RX/
    video_rx.py
    video_receiver_block.py
  scripts/
    run-qpsk-live-video-tx.sh
    run-qpsk-live-video-rx.sh
    lib/linux-gui-env.sh
  samples/
    sample.mp4                ← short clip for file mode
  run-tx.sh / run-rx.sh       ← thin wrappers (added by packager)
```

Build from the monorepo:

```bash
# Host app only
projects/ofdm-link/scripts/package-qpsk-live-video-host.sh
# → projects/ofdm-link/dist/ofdm-link-live-video-YYYYMMDD.tar.gz

# Full deliverable: SD/BOOT/FPGA-in-BOOT/kernel/rootfs + host + docs
projects/ofdm-link/scripts/package-qpsk-live-video-bundle.sh
# → output/plutosky-qpsk-live-video-demo-YYYYMMDD/
# → output/plutosky-qpsk-live-video-demo-YYYYMMDD.tar.gz
#    (gitignored under /output/)
```

Nothing else from `sim/`, `legacy/`, openwifi, or ZedBoard docs is
required to run or explain this demo.

---

## 7. Processing pipeline (short)

1. TX host: MP4/test/camera → JPEG ≤10 kB  
2. TX host: `CRC32‖JPEG` → 796-byte packets → differential QPSK + RRC  
3. TX board FPGA/AD9361: DAC + RF upconvert → TX1  
4. Air @ 2.45 GHz  
5. RX board AD9361/FPGA: downconvert + ADC → I/Q over libiio  
6. RX host: clock sync → CMA EQ → Costas → diff decode → bits  
7. RX host: find SYNC, check CRCs, rebuild JPEG → Qt window  

Full stage write-up: `DATAPATH.md` / monorepo `docs/live-video-datapath.md`.
