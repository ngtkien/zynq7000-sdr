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
- `fpga-platform` RTL simulation (`xsim` / Vivado): `projects/fpga-platform/tests/sim/run-sim.sh` (`dfe_rf`, 8/8), `projects/fpga-platform/tests/sim/run-sim-ofdm.sh` (`ofdm_phy`, 20/20), and `projects/fpga-platform/tests/sim/run-sim-sa.sh` (`sa_fft`, TC-SA-01..08)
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
  `dfe_rf` v2.1 `0x00020101` closed at `WNS +0.120 ns`, `ofdm_phy` v4.2
  `0x00040202` `WNS +0.016 ns`, `ofdm_trx_siso` v5.0 `0x00050002` closed at
  `WNS +0.047 ns`, and `ofdm_rx_mimo` v5.1 `0x00050103` closed at `WNS +0.013 ns`)
  via FPGA manager (`projects/fpga-platform/scripts/load-bypass-fpga.sh`) or
  repacked SD `BOOT.bin`. Both `.200` and `.201` were restored to `ofdm_trx_siso`
  `0x00050002` at Stage 3D (`CTRL=0x00000083`, `OFDM_CTRL=0x00001901`,
  `OFDM_TX_CTRL=0x04005D24`). Live-verified Wave 3 runs include `dfe_rf` v2.1
  on both boards, `ofdm_trx_siso` standalone `6..72 Mbps` loopback (`180/180`)
  & OTA (`4,716.3 kbps` 256 KiB `OFTA` @ 54M, `3,075.5 kbps` @ 72M,
  `6.052%`/`-24.36 dB` 72M OTA EVM; standalone PL TX without `libiio` DMA
  requires `DAC_DDS_SEL=2`: `0x79024418=2`, `0x79024458=2`; Test 3B.3 host
  inbound UDP `9900` blocked by `/etc/nftables.conf` after `.200` sent `4,874`
  OVID pkts), and `ofdm_rx_mimo` 2R2T loopback (`11/11`, deep-fade + Alamouti)
  & live OTA (`+1.78 / +1.65 dB` MRC gain). Fingerprint: DDS core `9.01.b`
  (vendor) -> `9.02.b` (custom PL). Reboot restores boot PL; `/lib/firmware` is
  RAM — recopy `bit.bin` after reboot.
  Docs: `projects/fpga-platform/docs/{runtime-load,block-design,dfe-rf-slot,ofdm-phy-slot,test-plan}.md`.
- Both boards expose the same Digilent USB serial string. Never rely on ttyUSB
  numbers or by-id; use `/dev/serial/by-path/` and do not run two readers on
  the same tty.
- openwifi upstream is blocked on these boards because they are clg400 while
  the openwifi plutosky_r2 bitstream targets clg484. Read
  `projects/ofdm-link/reports/hardware-openwifi/clg400-vs-clg484-rootcause.md` before any
  openwifi work. The hybrid FIT control experiment is complete and positive.
- **sa_fft PL spectrum analyzer v1.0 (`0x0001000A`) is live on `.200`** (build
  2026-12-14, post-route WNS `+0.025 ns`/WHS `+0.041 ns`, all constraints met;
  slot 3.4k LUT / 19 RAMB36 / 24 DSP; bitstream
  `output/fpga-platform/plutosky_7020-sa_fft/release/system_top.bit.bin`).
  `sa_daemon` streams frames on UDP 9902; host `--source pl` via
  `make sa-pl` (GUI) or `make pl-peek` (terminal ASCII). Default operating point
  is 61.44 MSPS / DECIM=2^6 -> 0.96 MHz span, 234.375 Hz RBW (DECIM=2^7 ->
  117.19 Hz, 480 kHz span; the AXI-Lite daemon copy cannot fit the 2.13 ms
  window at DECIM=2^5); PL max-hold trace `TRACE`/`SAFFHOLD`/`--pl-hold` and
  the RTL clear are live-validated; host LO-step stitching handles spans above
  1.05x fs_dec. PL zero-span power trace (`ZSPAN` + `STATUS[3]` frame type,
  `SAFFZS`, `tools/pl_zerospan.py`) is live: 10 ms/100 ms pulse -> width
  10.67 ms, period 100.00 ms, duty 10.8% at deem=8, PL rise/fall trigger
  (`TRIG_CFG`/`TRIG_TS`, `SAFFTRIG`, `--trig-level-db`) live-validated; 7/7
  RTL gates (`TC-SA-01..07`). The sparse noise floor without a signal is the 1/N integer FFT
  quantization floor (~-90 dBFS; -86 dBFS with Hann normalization), not missing data.
  dBFS calibration: the DDC scales the 12-bit ADC stream (full scale +-2048)
  x16 and the daemon adds the Hann +4.26 dB window normalization, so PL bins
  match the libiio PSD scale (CW: PL -10.28 vs libiio -9.85 dBFS; 16.6 MHz
  OFDM channel power PL -46.42 vs libiio -45.54 dBm); PL ACPR is floor-limited
  (-18.4 vs -34.7 dBc) — use the libiio path for ACPR/DANL.
  `sa_fft8k` profile (VERSION `0x0001000B`, 8192-pt FFT, `LOG2_N=13`) is built
  and live-validated (calibrated build, post-route WNS `+0.166 ns`/WHS
  `+0.014 ns`): daemon auto-detects N from `FFT_CFG[7:4]`; at DECIM=2^6 8192
  bins give 117.19 Hz RBW over 0.96 MHz (CW 1000.300234 MHz -10.72 dBFS,
  two-tone 50.039 kHz = 427 bins), at DECIM=2^7 58.59 Hz over 480 kHz (CW
  1000.100312 MHz). 8/8 RTL gates (`TC-SA-01..08`). 16384-pt does not fit the
  128 KiB AXI window; the board was restored to `sa_fft` (0x0001000A).
  Docs: `projects/fpga-platform/docs/sa-fft-slot.md` and the bench
  characterization report `docs/sa-fft-bench-report.md` (limits 70 MHz-6 GHz,
  29 Hz RBW, -80 dBFS PL floor, modulation/OFDM results, ACPR caveat).
- **Long-range UAV review (2026-12-14):** `user_slot_dfe_rf` v2.1 RTL sim 8/8 re-verified;
  `.200`/`.201` currently run `ofdm_rx_mimo` `0x00050103` / `ofdm_trx_siso` `0x00050002`
  (long-range bench profiles; sa_fft needs a reload if returning to SA work). Conducted
  SISO sweep (30 dB pad + TX atten, 2.495 GHz, RX gain 55, Polar CFR ON): reliable
  equivalent path loss 96 dB (5 MSPS QPSK 1/2, 3 Mbps), 100 dB (2.5 MSPS QPSK 1/2,
  1.5 Mbps), **103 dB (2.5 MSPS BPSK 1/2, 0.75 Mbps)**; 100 dB BPSK run 679/679 FCS-OK +
  110 decoded 720p frames (13.6 fps). 1x2 MRC +2.2..3.0 dB anchors; link budget 14.6 km
  @10 dB fade margin with 14 dBi antennas + 1x2 MRC. Phase 1 >1 km OTA test plan
  (Vietnam QCVN 54:2020/BTTTT 2.4 GHz limits — EIRP <=23 dBm/200 mW, PSD <=10 dBm/MHz,
  continuous non-adaptive EIRP <10 dBm; 2.495 GHz out-of-ISM; site/Fresnel geometry,
  alignment, logging, pass/fail, bench-to-field checklist) and one-command field runner
  (TX+RX+logs+plots, clean stop): `projects/ofdm-link/reports/rf-demos/long-range-ota-test-plan.md`,
  `rf-demos/ofdm-ota/run_long_range_field.py`, `scripts/run-long-range-field.sh`; sensitivity
  grid CSV in `results/long-range-modulation-review-2026-12-14/long-range-sensitivity-table.csv`;
  10-minute 100 dB BPSK soak PASS (`8,820` frames / 14.55 fps, `41,727/41,728` FCS-OK,
  0 dropped blocks; `results/.../soak-bpsk-100db-10min/`). Report:
  `projects/ofdm-link/reports/rf-demos/long-range-modulation-review.md` (§3.3 compares AD9361
  vs commercial Wi-Fi 6 MediaTek/Realtek/Qualcomm: band-limited 2.4/5/6 GHz, module
  sensitivity, NF/theoretical-floor and power-calibration caveat), calculator
  `rf-demos/ofdm-ota/long_range_link_budget.py`, results
  `results/long-range-modulation-review-2026-12-14/`.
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
