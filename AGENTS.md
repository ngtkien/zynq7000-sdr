# AGENTS.md — zynq7000-sdr workspace

## Language policy

- **All code and documentation must be written entirely in English.** This
  includes comments, docstrings, reports, milestone trackers, README files,
  commit messages, and any file content.
- Chat conversation with the user may be in Vietnamese, but nothing written
  into a file should be.

## Project layout

- `projects/ofdm-link/` — active project: OFDM link for image transfer (D0)
  and video streaming (D1) between two PlutoSky boards. The boards are now
  known to be original PlutoSky 7020/clg400 hardware, not PlutoSky R2/clg484.
  Milestone tracker in `milestones.md`, per-milestone reports in `reports/`
  (use `_template.md`).
- `projects/ofdm-link/sim/octave/` — validated 802.11a/g TX/RX reference models
  (Octave, MATLAB-compatible). How-to: `sim/octave/README.md`. Regression:
  `test_loopback.m` — must stay `== 12/12 gates passed ==` when editing PHY.
- `projects/ofdm-link/sim/refdec/` — independent Python validation chain used for
  brute-force cross-checks against openofdm golden captures.

## Hard-won lessons (read before touching DSP code)

- MATLAB/Octave integer division rounds instead of truncating — always cast
  bytes to double before bit arithmetic (`v = double(payload_bytes(k))`).
- Loopback validation cannot catch consistent-but-wrong implementations
  (the convolutional encoder tap-reversal bug passed 12/12 loopback gates).
  Validate every DSP block against external reference data.
- Receiver detection must use LTS-pair verification (twin correlation peaks
  exactly 64 samples apart), not plain STF autocorrelation plateaus.
- 802.11 scrambler is self-synchronizing (x^7+x^4+1); RX must not assume the
  TX seed.

## Verification commands

- Octave regression: `./projects/ofdm-link/ofdm-link sim` (or `cd projects/ofdm-link/sim/octave && flatpak run org.octave.Octave --no-gui --quiet test_loopback.m`) — expect `== 12/12 gates passed ==`
- Full Octave + Python `refdec` validation: `./projects/ofdm-link/ofdm-link sim all && ./projects/ofdm-link/ofdm-link refdec` (7/7 conducted golden captures)
- `fpga-platform` RTL simulation (`xsim` / Vivado): `projects/fpga-platform/tests/sim/run-sim.sh` (`dfe_rf`, 8/8) and `projects/fpga-platform/tests/sim/run-sim-ofdm.sh` (`ofdm_phy`, 20/20)
- Octave runs via flatpak (user scope): `flatpak run org.octave.Octave`

## Hardware access

- PlutoSky boards: ssh `root@<ip>` password `analog` (vendor firmware).
  Board at 192.168.5.200 confirmed reachable.
- Factory backup of PlutoSky SD + QSPI: `projects/ofdm-link/results/plutosky-factory-backup/` — restore before any firmware experiment goes wrong.
- Build machine: docker container `zed-petalinux` (ssh alias `petalinux-docker`), PetaLinux 2022.2. Setup script: `docker/petalinux/setup.sh`.

## Live state (2026-12-05)

- Both PlutoSky boards run vendor Linux `v0.38` (R1/clg400). Bench IPs:
  `.200` and `.201` (shared role defaults in `projects/ofdm-link/scripts/lib/bench-env.sh`:
  **TX = `192.168.5.201`**, **RX = `192.168.5.200`**; not persistent across
  power-cycles — restore with `ip addr add …/24 dev eth0` over Digilent UART
  `:1.1` by-path).
- **PL:** both boards support custom `fpga-platform` bitstreams (`bypass`,
  `dfe_rf` v2.0 `0x00020001` / v2.1 `0x00020101` sim, and `ofdm_phy`
  v4.2 `0x00040202`, closed at 250 MHz `WNS +0.016 ns` and live-verified on
  `.200`/`.201` incl. Stage 4 OTA SFO A/B, `calibrate-rx-iq.py`, `902.7 kbps`
  256 KiB file transfer, and standalone Cortex-A9 `pluto_ofdm_rx_daemon`) via
  FPGA manager (`projects/fpga-platform/scripts/load-bypass-fpga.sh`)
  or repacked SD `BOOT.bin`. Fingerprint: DDS core `9.01.b` (vendor) → `9.02.b`
  (custom PL). Reboot restores boot PL; `/lib/firmware` is RAM — recopy
  `bit.bin` after reboot. Default v4.2 `OFDM_CTRL = 0x00000901` (`bit[11]`
  `sfo_track_en=1`), telemetry at `0x88 OFDM_SFO_STATUS`.
  Docs: `projects/fpga-platform/docs/{runtime-load,block-design,dfe-rf-slot,ofdm-phy-slot,test-plan}.md`.
- Both boards expose the same Digilent USB serial string. Never rely on ttyUSB
  numbers or by-id; use `/dev/serial/by-path/` and do not run two readers on
  the same tty.
- openwifi upstream is blocked on these boards because they are clg400 while
  the openwifi plutosky_r2 bitstream targets clg484. Read
  `projects/ofdm-link/reports/hardware-openwifi/clg400-vs-clg484-rootcause.md` before any
  openwifi work. The hybrid FIT control experiment is complete and positive.
- Active RF application paths:
  - GNU Radio QPSK file transfer (`projects/ofdm-link/rf-demos/qpsk-file-transfer/`,
    `projects/ofdm-link/reports/rf-demos/file-transfer-qpsk.md`) and 360p live video
    (`projects/ofdm-link/rf-demos/qpsk-live-video/`,
    `projects/ofdm-link/reports/rf-demos/live-video-qpsk.md`). Accepted QPSK bench
    defaults: 2.45 GHz, 1.024 Mbps QPSK, 640x360 at 8 fps, JPEG max 10 kB,
    TX attenuation 10 dB, RX gain 35 dB, IIO buffer 32768 samples, video credit
    4096 bytes.
  - Hybrid FPGA+Host IEEE 802.11a OFDM OTA (`projects/ofdm-link/rf-demos/ofdm-ota/`,
    `projects/ofdm-link/reports/rf-demos/ofdm-ota-2board.md`) over `ofdm_phy`
    (6..54 Mbps, 256 KiB SHA-256 file transfer, 720p MJPEG live video).
  - Canonical demo video sample: `projects/samples/sample.mp4`.

## Historical live state (2026-06-10)

- Both PlutoSky boards currently run VENDOR firmware (no openwifi anywhere yet).
  Board probe: ssh root@<ip> pw `analog`; serial consoles on /dev/ttyUSB*.
  `.110` is an unrelated OpenWrt device on the home LAN — NOT a PlutoSky.
- openwifi buildroot build running in container petalinux-docker (docker name:
  `zed-petalinux`; ssh alias `petalinux-docker`) at
  /home/petalinux/owbuild/openwifi — log: /home/petalinux/owbuild/build.log
  (host-side copy of container home: .cache/petalinux-home/owbuild/)
- DEPLOYMENT DECISION: openwifi goes on SD CARDS, QSPI stays factory everywhere.
  Build artifact: openwifi-plutosky_r2-sdcard.img. Warning: upstream says the
  buildroot SPL boot chain never booted on plutosky hardware — fallback if it
  fails: keep vendor BOOT.BIN (proven), swap only kernel/dtb/rootfs on SD.
- SD backups BOTH boards done (byte-identical clones): projects/ofdm-link/results/plutosky-factory-backup/
  (mmcblk0p1-dd.gz = board1, mmcblk0p1-board2-dd.gz = board2)
- container needed `apt-get install curl` once (already done inside running
  container; Dockerfile fixed for rebuilds)
- BUILD FIX 2026-06-10: zlib-1.3.1.tar.xz is gone from zlib.net AND
  sources.buildroot.net (404). Exact original (sha256 38ef96b8...) recovered
  via web.archive.org (`web/2024id_/https://www.zlib.net/zlib-1.3.1.tar.xz`)
  and seeded into dl/zlib/. If other tarballs 404, try archive.org `id_` raw
  download first, then verify against the package .hash file.
- rootfs has NO python. IMG1 image transfer implemented twice: python reference
  + zero-dep C99 (imgtx.c/imgrx.c, shared sha256.c) in projects/ofdm-link/legacy/app/,
  both host-verified incl. corruption/path-traversal. VID1 UDP video transport
  (vidtx/vidrx) in progress. Cross-compile: arm-buildroot-linux-musleabihf-gcc
  in container output/common/host/bin once toolchain is built.
- refdec validation chain hardened 2026-06-10: no more exec-imports, argparse
  paths, Viterbi terminated/argmin modes, depuncture length checks, true 127-entry
  POLARITY. validate_frames.py: all 7 golden captures service_ok+fcs_ok+rate_match.

## Safety

- Read `.cursor/rules/publish-safety.mdc` before any git operation — this repo
  may be published; never commit secrets, license files, or binary artifacts.
