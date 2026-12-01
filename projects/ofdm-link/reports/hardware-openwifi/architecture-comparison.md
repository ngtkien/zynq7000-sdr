# Architecture comparison: pure software OFDM vs openwifi hardware PHY

Decision document for the image-transfer / video-streaming application on
2× PlutoSky R2. Date: 2026-06-10.

## The two architectures

### A. Pure software OFDM ("bespoke SDR link")

```
TX: app(C) → baseband OFDM samples → libiio local → cf-ad9361-dds DMA → AD9361 → RF
RX: AD9361 → cf-ad9361-lpc DMA → libiio local → app(C) sync/demod/decode → data
```

Everything above the sample level — framing, sync, CFO, channel estimation,
demodulation, FEC, reassembly — runs in software on the Zynq ARM cores.
The FPGA is used exactly as the vendor shipped it: a DMA pipe between the
AD9361 digital interface and ARM memory. No bitstream change, no firmware
change, no QSPI risk (apps live in ramdisk or a rebuilt SD uramdisk).

### B. openwifi hardware PHY

```
linux mac80211 (wlan0) → openwifi driver → FPGA: ofdm_tx/rx + xpu(µs-MAC) + DMA → AD9361 → RF
```

The OFDM PHY is implemented in FPGA logic running at the full 20 MSPS
real-time rate, plus the xpu block executing the microsecond-precision
802.11 MAC timing. The ARM only handles frames, not samples. Requires
replacing the firmware (buildroot image via QSPI/DFU or SD boot) because
the FPGA design and kernel drivers are openwifi-specific.

## Fundamental difference: who owns time

This is the core distinction everything else follows from.

**802.11 is a deadline protocol.** After receiving a frame, the receiver
must transmit an ACK within SIFS = 16 µs (a/g). A cortex-A9 running Linux
with PREEMPT has jitter measured in hundreds of microseconds to
milliseconds. No amount of optimization makes software-only 802.11
interoperable — this is precisely why openwifi puts the MAC timing in the
FPGA xpu. If you want to BE wifi, hardware assistance is not optional.

**A bespoke link has no deadlines.** We design the protocol ourselves:
loose TDD slots, generous guard times (100 µs or even 1 ms), acknowledgments
whenever convenient. The ARM jitter that kills 802.11 is irrelevant here.
That single degree of freedom is what makes the pure-software architecture
possible at all.

## Quantitative comparison

| Aspect | A. Software OFDM | B. openwifi |
|---|---|---|
| Sample rate | 0.5–2 MSPS (CPU-limited) | 20 MSPS (FPGA real-time) |
| PHY throughput | ~0.2–1 Mbps realistic | up to 54 Mbps (802.11a/g rates) |
| RF bandwidth | 0.5–2 MHz (narrowband) | 20 MHz |
| CPU cost | 1–2 cores continuously busy | near zero (FPGA does the work) |
| Latency / jitter | ms-scale, loose | µs-scale deterministic in FPGA |
| Interface to apps | custom protocol you write | standard wlan0 — IP, UDP, TCP, ssh |
| Standards compliance | none — proprietary waveform | real 802.11a/g/n ( interoperates with laptops/phones ) |
| MAC | DIY TDD/ALOHA — simple | CSMA/CA hardware-timed, proven |
| Security | DIY or none | WPA2 via standard linux stack |
| Rate adaptation | manual design | driver + mac80211 minstrel |
| Maturity risk | our own code end-to-end | battle-tested driver, board officially supported |

## What you give up when NOT using openwifi

1. **Throughput — roughly two orders of magnitude.** 20 MSPS vs ~1 MSPS
   sample rate, plus FPGA parallelism vs CPU serialization. For image
   transfer this only changes wait time; for video it decides what
   resolution/framerate is even possible (see below).
2. **IP networking for free.** With openwifi the boards get wlan0 and the
   application layer is trivial: ssh/scp for images, ffmpeg/gstreamer or
   even a plain UDP socket for video — off-the-shelf tools, standard
   protocols, NAT/routing/encryption included. With software OFDM the
   entire stack — framing, reliability, ordering, retransmit, flow
   control — is ours to design, implement, and debug. It is exactly the
   layer where networks eat time.
3. **CSMA/CA and interference coexistence.** openwifi listens-before-talk
   in hardware. A bespoke TDD link is fine on a bench in a clean band,
   but it does not share spectrum politely. For a two-board demo this is
   acceptable; for anything deployed it matters.
4. **Ecosystem debugging tools.** openwifi link problems can be inspected
   with wireshark/tcpdump on either end, iw/iwconfig statistics, plus the
   CSI side-channel. The bespoke link's observability is only as good as
   the instrumentation we write ourselves.
5. **The 1 km+ ambition.** Range comes from link budget: noise bandwidth
   is actually *better* for the narrowband software link (−13 dB noise for
   1 MHz vs 20 MHz!), but openwifi's higher TX power efficiency, mature
   AGC, standard ACKs and retransmission, plus the ability to drop to
   6 Mbps BPSK with real coding gain make long-range far more predictable.
   Narrowband helps noise but the software link's simplified/no-FEC design
   gives some of it back.

## What you gain without openwifi

1. **Zero irreversible operations.** No bitstream build, no QSPI flash, no
   firmware replacement. Factory state is a boot-mode jumper away. All the
   backup/recovery complexity disappears.
2. **The PHY is *yours*.** Every block is inspectable, modifiable,
   testable — the direct continuation of the validated octave models.
   For learning how radios actually work, nothing compares. The theory
   phase (M-C0…M-C2) feeds straight into implementation instead of being
   a side reference.
3. **Freedom from 802.11 constraints.** Want a longer CP for multipath?
   Different pilot pattern? Huge guard intervals for sloppy TDD? Custom
   pilot tones for CFO tracking? Narrowband for range? All legal here —
   the waveform serves the application instead of the standard.
4. **No real-time requirements.** Software bugs degrade throughput instead
   of breaking interoperability. Iteration is compile-scp-run, no FPGA
   tools in the loop.
5. **Symmetry and simplicity.** Both boards identical, one codebase,
   peer-to-peer by construction — no AP/client asymmetry to configure.

## Application feasibility per architecture

### Image transfer (D0)
- Software OFDM at ~300 kbps: a 1 MB image in ~30 s; a 100 KB image in ~3 s.
  Perfectly fine for the demo. CRC-per-frame + selective retransmit design
  already prototyped in octave (M-C2).
- openwifi: seconds regardless. Trivial.

### Video streaming (D1)
- Software OFDM: viable only at low bitrates — think 320×240 @ 10–15 fps
  H.264/H.265 at 200–400 kbps, MJPEG is too heavy. Needs loss-tolerant
  design: drop corrupted frames, keyframe on demand. Demanding but
  possible — and honestly the interesting engineering challenge.
- openwifi: 720p H.264 at 2–5 Mbps is comfortable, even multiple streams.
  The question stops being "can we" and becomes "which camera".

## Effort and risk profile

| Work item | A. Software OFDM | B. openwifi |
|---|---|---|
| OS/firmware work | none (vendor as-is) | buildroot/PetaLinux build + flash + recovery risk |
| PHY implementation | port octave→C, NEON optimization — weeks, fully in our control | already done in FPGA — zero effort |
| MAC/protocol | design + implement — days-to-weeks | exists, mature |
| App layer | custom protocol — days | standard sockets — hours |
| Debuggability | total visibility, our bugs | opaque FPGA internals when misbehaving, but rarely misbehaves |
| Main risk | CPU budget / performance disappointment | integration/firmware flashing, openwifi-on-plutosky real-world quirks |

## Suggested reading of the tradeoff

The two architectures are not enemies; they answer different questions:

- **"Can we build a radio ourselves and understand every microsecond of it?"**
  → software OFDM. The image appears on the far screen because *your*
  synchronization loop locked, *your* Viterbi-decision-equivalent demapper
  sliced correctly. Nothing is a black box.
- **"Can we move real data fast and far with standard tools?"**
  → openwifi. The PHY disappears below the noise floor of the problem and
  the work becomes ordinary networking.

The natural sequence for this project is arguably A-then-B: the software
link delivers the first image transfer milestone with zero hardware risk
and validates the entire application stack (fragmentation, reassembly,
display), then openwifi — whose buildroot path for plutosky_r2 is
officially supported — upgrades the same applications to high throughput
and real range by swapping the transport underneath. The application
protocol design (frame format, CRC, retransmit logic) carries over
unchanged either way.
