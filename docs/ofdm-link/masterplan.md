# OFDM image/audio link ZedBoard ↔ PlutoSky R2 — master plan

Mission: transfer images and audio between the ZedBoard and the PlutoSky R2
over an OFDM radio link. Demo target **20–30 m** first, architected so it can
grow toward **1 km+** later.

Decisions locked with the user (2026-11-27):

| Question | Decision |
|---|---|
| Distance | Demo at 20–30 m, extend toward 1 km+ later |
| PHY ambition | "Just make the link work" — use **openwifi** (which *is* standard-compliant 802.11a/g OFDM) as the radio link; do not write a custom PHY |
| Simulation | GNU **Octave** (MATLAB-compatible `.m`), cross-checked against real signals captured from the running link |
| OS | Custom **PetaLinux** image serving both boards (Yocto alternative noted) |

## 0. The key insight — this is integration, not invention

Everything this project needs already exists somewhere in this workspace:

| Need | Already have | Where |
|---|---|---|
| Working OFDM PHY+MAC | openwifi (802.11a/g, full mac80211 stack) | `repos/open-sdr/openwifi` |
| FPGA bitstream, ZedBoard | prebuilt `system_top.xsa` (zed_fmcs2) | `repos/open-sdr/openwifi-hw-img/boards/zed_fmcs2/sdk/` |
| FPGA bitstream, PlutoSky R2 | prebuilt `system_top.xsa` (plutosky_r2) | `repos/open-sdr/openwifi-hw-img/boards/plutosky_r2/sdk/` |
| Devicetree, both boards | `devicetree.dts/.dtb` per board | `repos/open-sdr/openwifi/kernel_boot/boards/` |
| AP↔client two-board recipe | step-by-step app note, *exactly* this use case | `repos/open-sdr/openwifi/doc/app_notes/ap-client-two-sdr.md` |
| Long-range knobs | TX power, RX sensitivity, CCA/LBT threshold, arbitrary frequency, rate control | `doc/app_notes/frequent_trick.md` |
| Golden OFDM captures for the simulator | conducted + radiated 802.11 IQ recordings | `repos/open-sdr/openofdm/testing_inputs/` |
| Real CSI/IQ capture from the live link | openwifi `side_ch` channel + MATLAB-oriented CSI notes | `doc/app_notes/csi.md` |
| PetaLinux workflow | documented, scripted, containerized | `docs/petalinux-build-workflow.md`, `scripts/penta-linux.sh` |
| Working proof the link closes | ZedBoard already validated as openwifi AP on real hardware | previous lab session, `docs/plutosky/first-boot-notes.md` |

So the plan is four parallel workstreams (OS, link, simulation, application)
plus a strictly-optional bitstream workstream, sequenced so that **the radio
demo does not wait for the OS work**.

## 1. System architecture

```
        ZedBoard + FMCOMMS2/3                      PlutoSky R2
 ┌──────────────────────────────┐   802.11a/g OFDM  ┌──────────────────────────────┐
 │ PetaLinux OS (custom)        │  2.4 GHz (ISM)    │ PetaLinux OS (custom)        │
 │  ├─ openwifi driver stack    │ ◄───────────────► │  ├─ openwifi driver stack    │
 │  │   sdr.ko + openofdm_rx/tx │   20–30 m demo    │  │   sdr.ko + openofdm_rx/tx  │
 │  ├─ hostapd  (AP role)       │   1 km+ roadmap   │  ├─ wpa_supplicant (client)  │
 │  ├─ transfer app (sender)    │                   │  ├─ transfer app (receiver)  │
 │  └─ iio / CSI capture tools  │                   │  └─ iio / CSI capture tools  │
 │ BOOT.BIN + zed_fmcs2 dtb     │                   │ BOOT.BIN + plutosky_r2 dtb   │
 └──────────────────────────────┘                   └──────────────────────────────┘
        ▲                                                    ▲
        └──────────── shared rootfs (one image) ─────────────┘
              per-board boot artifacts only: BOOT.BIN, dtb
```

Roles are symmetric-capable: either board can be AP or client, sender or
receiver. Default: ZedBoard = AP/sender (Ethernet-friendly, OLED debug
display), PlutoSky = client/receiver (small, remote).

## 2. Workstream A — one PetaLinux OS for both boards

Goal: a single Yocto/PetaLinux rootfs that boots on both boards, with
per-board boot artifacts. Both boards are XC7Z020 + AD9361, so userspace is
100% shared; only `BOOT.BIN` (bitstream inside) and the devicetree differ.

### A0 — Fact verification (0.5 day, prerequisite)

- [ ] Read `generatedVersion` inside both XSAs (`unzip -p system_top.xsa
  xsa.xml | grep -i version` or inspect in Vivado) — PetaLinux **must match**
  the Vivado version that produced the XSA. zed_fmcs2 is known-good with
  2022.2 (existing workflow). plutosky_r2 is from branch
  `add-plutosky-r2-board` — verify.
- [ ] Diff `kernel_boot/boards/plutosky_r2/devicetree.dts` against zed_fmcs2 —
  confirm clocks, USB, Ethernet, GPIO differences; this file feeds the
  PetaLinux machine config.
- [ ] Confirm PlutoSky SD-boot path: boot switch to SD, FIT image layout —
  the custom OS goes on SD, **QSPI stays untouched** (unbrickable, see
  `docs/plutosky/firmware-and-boot.md`).

### A1 — ZedBoard PetaLinux baseline (mostly done)

The existing `scripts/penta-linux.sh` flow builds a console image from the
zed_fmcs2 XSA. Finish/verify: boot on hardware, Ethernet up, `iio_info -l`
sees the AD9361.

### A2 — Package the common rootfs content

Add to the image recipe (shared by both boards):

- `libiio`, `iio-tools`, `python3` + `pyadi-iio`
- `hostapd`, `wpa-supplicant`, `iw`, `iperf3`
- openwifi kernel modules: `sdr.ko`, `openofdm_rx/tx`, `rx_intf`, `tx_intf`,
  `xpu`, `side_ch`, `xilinx_dma` — built out-of-tree against the ADI kernel
  (`driver/make_all.sh` flow; check kernel version alignment with the ADI
  kernel openwifi pins — see risk R3)
- the transfer application (workstream D) as a recipe or overlay
- quality of life: `openssh`, `rsync`, `tcpdump`, `vim`/`nano`, `htop`

### A3 — PlutoSky machine

- [ ] New PetaLinux project (or machine config) from the plutosky_r2 XSA
- [ ] Port the devicetree: start from
  `kernel_boot/boards/plutosky_r2/devicetree.dts`, merge PetaLinux-generated
  nodes (that dts is written for the vendor/openwifi boot flow — expect to
  reconcile clock and USB gadget entries)
- [ ] Boot from SD. Verify: serial console, AD9361 probes (`dmesg | grep
  ad9361`), Ethernet and/or USB gadget networking
- [ ] Confirm the **same rootfs tarball** boots unmodified — only `/boot`
  differs. That is the deliverable of workstream A.

### A4 — openwifi on both, on the custom OS

Load the driver stack on both boards running the custom image; replicate the
fosdem.sh/wgd.sh setup (scripts copied into the rootfs). Gate: association +
ping between boards. From here, workstream B continues on the custom OS.

### Note on vanilla Yocto

PetaLinux is recommended because the repo already documents and scripts it
(`build-machine.env`, container, `<build-machine>`). A pure-Yocto equivalent
(meta-xilinx + meta-adi + a custom meta-layer with two MACHINEs sharing one
image recipe) is architecturally cleaner for the two-boards-one-rootfs story
— if the PetaLinux machine-split becomes painful, that is the migration
path. Not a day-one decision.

## 3. Workstream B — the OFDM link, 20–30 m now, 1 km+ roadmap

**Important: B does not wait for A.** The first link bring-up uses the images
that already work *today*: openwifi OpenWrt on the ZedBoard (validated) and
the vendor/openwifi buildroot on the PlutoSky. The custom OS inherits the
proven configuration in A4.

### B0 — Indoor bench link, few meters (the openwifi app note verbatim)

Follow `doc/app_notes/ap-client-two-sdr.md`:

- ZedBoard: `fosdem.sh` → hostapd AP `openwifi` (already proven transmitting
  beacons on real hardware)
- PlutoSky: `wgd.sh` → `wpa_supplicant` associate
- Gates: association, ping, `iperf3` throughput number recorded as baseline

Caution from the app note: keep TX/RX antennas orthogonal-ish for isolation;
for a **cable** connection use heavy attenuation (`init_tx_att`) and only
connect after both sides are up — AD9361 tuning transients can damage the
other receiver.

### B1 — 20–30 m demo link

- [ ] LOS placement, antennas vertical, both boards at same height
- [ ] Measure: RSSI at receiver (`iw dev sdr0 station dump`), packet loss,
  iperf3 vs distance; fill a small table at 5/10/20/30 m
- [ ] Tune knobs from `frequent_trick.md` as needed: TX attenuation 0 dB
  (max power), RX sensitivity threshold, disable background-scan frequency
  hopping with `set_restrict_freq.sh` locked to the operating channel
- [ ] Fix rate or let rate control decide; record which MCS the link
  settles on — this matters for the app layer's expectations

### B2 — Application traffic over the link (ties into D)

Gates: image transferred end-to-end with checksum OK; audio stream plays
with acceptable dropouts. If audio glitches: iperf3 jitter measurement, then
tuning (fixed lower MCS trades bandwidth for robustness — audio needs very
little).

### B3 — Range-extension roadmap (how 20–30 m becomes 1 km+)

Engineering levers, in order of cost/benefit:

1. **Directional antennas both ends** — two 14 dBi panels add ~28 dB budget;
   alignment becomes part of the demo setup
2. **Lower frequency** — openwifi supports *arbitrary frequency* operation
   (README section + `set_restrict_freq.sh`); moving the same 20 MHz OFDM
   waveform from 2440 MHz to e.g. a sub-GHz ISM-ish band gains ~15 dB of
   path loss for free. **Caveats:** PlutoSky R2's TC1-1-13MX+ balun is a
   2.4 GHz part — verify actual TX output at low frequency before relying on
   it (measure with the spectrum path); antennas grow physically; check
   local regulation. This is exactly why the plan measures first.
3. **Lower MCS / narrower effective bandwidth** — sensitivity at MCS0
   (~-90 dBm class) is the baseline; nothing narrower exists in standard
   openwifi, treat anything beyond as research
4. **External PA/LNA** — openwifi docs link a community-proven PA mod
   (issue #53); the "New PlutoSky" variant, if that's what your unit is,
   already carries TX amplifiers — verify which front-end you have before
   buying anything
5. **Link budget discipline** — 1 km FSPL at 2.4 GHz is 100 dB; write the
   budget table (TX power, antenna gains, losses, sensitivity) and only
   attempt the distance when the table shows ≥10 dB margin. No guessing.

### B4 — Characterization for the simulator (ties into C)

While the link runs: capture CSI (`side_ch` — see `doc/app_notes/csi.md`)
and raw IQ. These become ground truth for the Octave model in C2/C3 — the
simulation is validated against *your own RF link*, not textbook noise.

## 4. Workstream C — OFDM simulation in Octave (MATLAB-compatible)

Purpose: understand and *verify* what the hardware link does — decode real
802.11 OFDM by hand. Install once: `sudo pacman -S octave` (11.3.0 in repos).
Write `.m` files in MATLAB-compatible subset so they run in real MATLAB
unchanged if a license appears later.

### C0 — 802.11a/g TX model (pure simulation)

- [ ] `ofdm_tx.m`: scrambler → convolutional encoder (rate 1/2, puncturing
  for higher rates) → interleaver → mapper (BPSK/QPSK/16QAM/64QAM) → pilot
  insertion → 64-IFFT → CP insertion → LTF/STF preamble synthesis
- [ ] Verify against the 802.11a standard test vectors / self-consistency

### C1 — RX model + validation on golden captures

- [ ] `ofdm_rx.m`: packet detection (Schmidl-Cox on the short preamble),
  CFO estimation + correction, timing sync, FFT, channel estimation from
  LTF, per-subcarrier equalization, deinterleaver, Viterbi decoder
- [ ] **Golden validation**: run it on `repos/open-sdr/openofdm/testing_inputs/`
  (conducted + radiated real captures) — openofdm ships a Python decoder
  too, so cross-check outputs byte-for-byte. This is the moment the
  simulation becomes trustworthy.

### C2 — Channel realism

- [ ] Add channel models: AWGN → multipath (tapped delay line) → CFO/SFO
  impairment injection; measure BER vs SNR curves per MCS
- [ ] Compare with the *measured* CSI from the real link (B4): does the
  model channel look like the real channel at 20–30 m? This comparison is
  the research-grade deliverable of the whole workstream.

### C3 — Live capture decode (stretch)

Feed IQ captured beside the running openwifi link into `ofdm_rx.m` and
decode actual over-the-air packets. All pieces exist (CSI capture path +
validated decoder) — this is "only" integration, and it is the demo that
makes people understand OFDM.

## 5. Workstream D — the application: images and audio

Deliberately simple on top of IP — the novelty is the radio, not the
protocol:

### D0 — Baseline with standard tools

- [ ] Image: `scp`/`netcat` + SHA256 verification; measure transfer time vs
  file size on the 20–30 m link
- [ ] Audio: `ffmpeg`/`opusenc` stream over UDP/RTP — Opus at 32–64 kbps is
  nearly free at even MCS0 throughput (~3–5 Mbps real)

### D1 — Small custom transfer app (Python, ships in the OS image)

- [ ] Sender/receiver pair: chunking, sequence numbers, CRC per chunk,
  ACK/retransmit over UDP — demonstrates reliability engineering on a lossy
  link and doubles as a link-quality instrument (loss/rtt stats printed)
- [ ] Receiver reassembles images progressively; audio mode uses jitter
  buffer. Runs **on the boards** (that is what the custom OS is for), host
  only for display/storage

### D2 — Demo polish

OLED on the ZedBoard shows link status (the M0.O OLED work already exists!);
a script that runs the whole demo end-to-end; recorded numbers go into a
results table in the docs.

## 6. Bitstream — the answer to "làm lại bitstream?"

**Not needed to reach the mission.** Both boards have prebuilt, proven
openwifi bitstreams; the PetaLinux flow consumes the same XSAs. Bitstream
work is an explicit optional phase, in increasing depth:

| Level | Work | When it makes sense |
|---|---|---|
| L0 (default) | Use prebuilt XSA both boards | Now — everything above assumes this |
| L1 | Rebuild unmodified from `openwifi-hw` source to prove the toolchain | When you want Vivado practice without risk |
| L2 | Small customizations: OLED merge pattern (already proven on zed!), GPIO status LEDs, `tx_intf` power tweaks | After the demo works |
| L3 | FPGA-accelerated custom blocks in the datapath | Research territory — `wifi6-zed-lab` M4 already sketches this direction; openofdm RX core is the reference design |

## 7. Risks and mitigations

| # | Risk | Mitigation |
|---|---|---|
| R1 | PlutoSky PetaLinux boot fails — devicetree mismatch (vendor clocking: 10 MHz ref + hardware PLL differs from stock Pluto) | Use the vendor/openwifi `devicetree.dts` as ground truth, not ADI's stock pluto dts; serial console debugging is documented in `docs/plutosky/connecting.md`; fallback: keep vendor boot chain for PlutoSky and only unify rootfs |
| R2 | XSA/PetaLinux version mismatch | A0 verification step exists precisely for this; match versions or rebuild XSA (L1) |
| R3 | openwifi modules vs kernel version in PetaLinux (openwifi pins ADI kernel) | Build against the ADI kernel branch openwifi uses, via PetaLinux external-source recipe; worst case: the proven buildroot/OpenWrt images remain the link platform while the OS catches up — the demo never blocks |
| R4 | PlutoSky R2 balun kills sub-GHz range-extension plan | Measure before relying (B3 step 2); the 2.4 GHz + directional antenna path works regardless |
| R5 | 2.4 GHz ISM congestion in real environments | Frequency flexibility + restrict_freq; pick clean channel; directional antennas help interference as much as range |
| R6 | QSPI bricking on PlutoSky | Plan never touches QSPI — SD boot only. Keep the factory SD backup (already documented) |
| R7 | Octave missing communications-toolbox pieces (e.g. Viterbi) | Implement Viterbi in plain `.m` (textbook algorithm, well-understood); openofdm's Python decoder cross-checks correctness |

## 8. Sequence and dependencies

```
A0 facts ──┬─► A1 zed baseline ─► A2 rootfs ─► A3 plutosky boot ─► A4 openwifi on custom OS ─┐
           │                                                                                 ▼
B0 bench link (existing images!) ─► B1 20–30m ─► B2 app traffic ──────────────► final demo on custom OS
           │                                        ▲                           (D2)
           └──► B4 CSI/IQ capture ─► C2/C3 validation
C0 TX model ─► C1 golden decode ─► C2 channel realism
D0 standard tools ─► D1 custom app ─► D2 demo polish
```

- **B0 can start this week** — no dependency on anything new
- A and C are parallel background tracks; D1 needs the OS (A2 minimum)
- Nothing in B/C/D requires any Vivado work

## 9. Immediate next actions

1. `sudo pacman -S octave` — unblock workstream C
2. B0: bench-link the two boards with existing images per the app note —
   the single highest-value hour in the whole project
3. A0: read both XSA versions; decide PetaLinux version pin
4. Back up the PlutoSky factory SD/QSPI state before any OS experiment
   (documented in `docs/plutosky/firmware-and-boot.md`)
5. Create `projects/ofdm-link/` as the home for the Octave models, transfer
   app, and results tables (suggested layout: `octave/`, `app/`, `results/`,
   `README.md` mirroring wifi6-zed-lab conventions)
