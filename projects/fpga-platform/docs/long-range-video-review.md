# PlutoSky 7020 video link and RF instrument review

16 December 2026 · Review of the local working tree, including uncommitted sources

See the [two-board frequency and bandwidth sweep](../../ofdm-link/reports/rf-demos/video-link-sweep.md) for the conducted video results and the recommended mode.

## Follow-up after the fixes

The original assessment below records the pre-fix behavior. The current
working tree includes these changes.

* The receiver releases blocks in order, allows late parity, counts missing
  sequences and distinguishes a partial shutdown group from a lost group.
  The [field runner](../../ofdm-link/rf-demos/ofdm-ota/run_long_range_field.py#L336)
  checks packet and frame gaps, CRC errors, daemon shutdown and send errors.
  Marginal and failed runs return nonzero. The TX preflight checks the
  configured power cap and video input. See the
  [updated field criteria](../../ofdm-link/reports/rf-demos/long-range-ota-test-plan.md#L300).
* The BPSK example now uses a 12.480 ms packet and a 14.352 ms send interval.
  Its default H.265 target is 275 kbps. The 6+3 group flush threshold is
  161.46 ms, allowing more full groups than the original 120 ms setting.
* Both MIMO completion toggles cross once before fan-out. The analyzer now
  synchronizes enable and acknowledges configuration changes. Vivado
  out-of-context synthesis on XC7Z020 CLG400 showed zero critical CDC
  findings for both slots. Both reports still include CDC-6 and CDC-15
  warnings for multi-bit and clock-enable crossings.
* The analyzer daemon checks sequence equality around metadata and raw bins
  before conversion. The offline C test injects a commit during the copy,
  including counter wrap. The daemon also cross-compiled for ARM.
  S21 exports label the unmeasured Touchstone fields.
* Regressions passed across XSim (47/47), Octave (12/12), OFDM and field
  host tests (38/38), VNA-SA (30/30), standalone daemons (13/13) and
  `make -C projects/fpga-platform/target test-snapshot`.

### Local H.265 transport comparison

Each 32-second run used the repository sample and a localhost UDP-to-TCP
bridge with 2.5 MSPS BPSK pacing. All three runs had zero dropped blocks.
The elapsed average includes startup. The block delay starts after MPEG-TS
buffering and ends at ordered reassembly.

| Target kbps | TS goodput kbps | Packets | Decoded frames | Mean fps | Block p95 ms | Max TS queue ms |
|---:|---:|---:|---:|---:|---:|---:|
| 275 | 356.94 | 1,903 | 453 | 14.16 | 87.25 | 291.76 |
| 300 | 380.68 | 2,025 | 455 | 14.22 | 87.22 | 230.71 |
| 350 | 411.14 | 2,189 | 427 | 13.34 | 87.43 | 215.69 |

At 275 kbps the previous flush interval sent 2,192 packets for the same
453 frames. The change saved 13.2% of sends in this comparison. The lower
target also had the longest observed TS queue wait. Compare both 275 and
300 kbps with native motion footage before choosing a latency target.

Full-board routing, live SA copy timing, camera-to-display latency, RF
calibration and outdoor testing remain open. No board was reconfigured.
Existing images predate these RTL changes. Rebuild and explicitly load the
new profiles for hardware verification because profile IDs have not changed.

## Original assessment

**Decision. Keep the narrowband OFDM design.** The two boards have demonstrated sustained video at high equivalent loss on the bench. A measured outdoor kilometre, bounded live latency and calibrated receiver sensitivity remain open. Resolve loss accounting, video pacing and two clock crossings before treating a field run as acceptance evidence.

I ran local simulations, host tests, a loss injection, offline encodes, the field planner in plan-only mode and detailed Vivado reports on saved routed checkpoints. I reviewed existing bench records. I did not access the boards, transmit, rebuild the FPGA images or change the implementation.

## What the hardware has demonstrated

The [PlutoSky design](../boards/plutosky_7020/system_bd.tcl) uses the original XC7Z020 CLG400 and AD9361. The split suits the available fabric. The TX board runs `ofdm_trx_siso` with hardware modulation and peak reduction. The RX board runs `ofdm_rx_mimo` with joint timing, channel estimation, combining and decoding. ARM daemons move packets. The host handles FFmpeg, MPEG-TS and GF(256) erasure coding. The link still depends on host processing.

| Evidence | Result | Interpretation |
|---|---|---|
| [10-minute conducted soak](../../ofdm-link/results/long-range-modulation-review-2026-12-14/soak-bpsk-100db-10min/summary.json) | 2.5 MSPS BPSK 1/2, SISO, 100 dB equivalent loss. 8,820 decoded frames, 14.55 fps average, 414.09 kbps of TS, 41,727 good FCS out of 41,728, one recovered block | Strong evidence for sustained bench operation. The 1,000 m field in the JSON is a planner input. |
| [Short conducted sweep](../../ofdm-link/reports/rf-demos/long-range-modulation-review.md#L180) | 5 MSPS QPSK at 96 dB had 1 bad FCS in 810. At 2.5 MSPS, QPSK at 100 dB had 3 in 603 and BPSK at 103 dB had 37 in 537 | The last point needed 21 recovered blocks. At 105 dB BPSK decoded zero video frames. Treat 103 dB as an edge observation. |
| [Short bench air path](../../ofdm-link/reports/rf-demos/long-range-video-1km.md) | About 65 dB air loss plus 35 dB programmed attenuation. 186 H.264 frames at 15.12 live fps with +2.20 dB reported MRC gain | Useful diversity evidence. Physical separation of 1 km remains unverified. The weak-link comparison changed both MRC and FEC, so it cannot isolate either gain. |

The conducted tests used a 30 dB pad plus programmed attenuation at 2.495 GHz. The measurements support relative comparisons on this setup. The assumed +15.8 dBm launch reference needs measurement at the connector with the actual waveform. Record power versus attenuation, cable and pad losses and uncertainty before reporting sensitivity in dBm.

## Findings in priority order

### 1. A whole missing block can escape the drop counter

[OlrvBlockAssembler.feed](../../ofdm-link/rf-demos/ofdm-ota/ofdm_long_range_video.py#L633) counts displaced entries in its pending map. A block with no received chunks never enters that map. [The verdict](../../ofdm-link/rf-demos/ofdm-ota/run_long_range_field.py#L336) uses FCS failures divided by frames that reached an FCS decision. Missed acquisitions are invisible to that ratio.

I fed all nine packets of blocks 0 and 2 in one session, omitting block 1. The assembler returned two good blocks and zero drops. With synthetic counters of 27 packets sent, 18 good FCS, zero bad, 10 fps and one lock sample, the evaluator returned **PASS**. This matters during a deep fade even if application FEC works perfectly.

The soak itself has matching TX and total FCS counts. Its 41,728 sends equal 4,636 complete nine-packet groups plus four packets. The 4,637 started and 4,636 completed blocks are consistent with shutdown during the final group. The test above does not establish hidden loss in that run.

**Fix first.** Track missing sequence numbers per session, allow a bounded reorder interval, count CRC failures separately and reconcile complete groups after draining. Distinguish startup, shutdown and outages. Test loss of a whole group, four erasures, delayed parity, restart and a three-second blackout. Enforce the [field plan's outage criterion](../../ofdm-link/reports/rf-demos/long-range-ota-test-plan.md#L300) using last-good timestamps. Return a failing process status for failed runs and cleanup errors. The [current runner](../../ofdm-link/rf-demos/ofdm-ota/run_long_range_field.py#L677) can log a stop error and still exit zero.

### 2. The BPSK video setting has very little headroom

[TX pacing](../../ofdm-link/rf-demos/ofdm-ota/ofdm_long_range_video.py#L1792) spaces 1,152-byte PSDUs by 1.15 times the estimated duration. Six data packets carry 1,128 TS bytes each and three more carry parity. At the reported 12.403 ms per packet the ideal full-block limit is

```text
6 × 1,128 × 8 / (9 × 12.403 ms × 1.15) = 421.8 kbps
```

The soak used 98.2% of this ceiling. Partial groups, OS scheduling and socket delays reduce capacity further. [The sample-count helper](../../ofdm-link/rf-demos/ofdm-ota/ofdm_phy_host.py#L241) starts at T1 and includes 128 training samples. [The transmitter](../rtl/ofdm_phy/ofdm_tx_modulator.v#L1027) emits 320 preamble samples. Add the omitted 192 samples in the airtime calculation only. At 2.5 MSPS that adds 76.8 µs, giving 12.480 ms and about 419.2 kbps if the same pacing factor is retained.

I used the [encoder settings](../../ofdm-link/rf-demos/ofdm-ota/ofdm_long_range_video.py#L740) with H.265, 1280×720, 15 fps, two loops of the 30-second sample, real-time throttling disabled and output limited to 60 seconds. Each encode produced 900 frames. I grouped TS byte positions from ffprobe into consecutive 15-frame windows.

| Encoder target | Average TS kbps | Peak window kbps | Windows over 421.8 kbps |
|---:|---:|---:|---:|
| 350 | 434.6 | 496.3 | 40/60 |
| 300 | 381.5 | 439.2 | 3/60 |
| 275 | 356.4 | 409.1 | 0/60 |

These are source demand measurements. They show a risk of backlog or source throttling. The logs lack capture-to-display timestamps, so the actual delay is unknown. The default sample is 640×360 at 15 fps, scaled to 720p. Missing input files silently select a test pattern. Record the source and test native camera footage with motion.

**Recommendation.** Compare 275 and 300 kbps on BPSK and retain 350 kbps on 2.5 MSPS QPSK when margin permits. Log source frame ID, timestamps, queue age, send errors, freezes and recovery after a lost keyframe. Measure the 95th percentile and maximum delay over a sustained run. A full nine-packet group takes about 128 ms of paced service. Adding parity or interleaving also spends latency.

### 3. Positive timing slack coexists with custom clock-crossing risks

Saved implementation reports show setup slack of +0.047 ns for SISO, +0.013 ns for MIMO, +0.025 ns for the 4K analyzer and +0.166 ns for 8K. MIMO uses 39,403/53,200 LUTs and 183/220 DSPs. Preserve separate profiles and rerun implementation after RTL changes. These numbers describe existing builds.

I ran `report_cdc -details` on the saved `ofdm_rx_mimo` and `sa_fft` routed checkpoints and filtered for `user_slot_0`. Two findings deserve attention under [TC-IMP-02](test-plan.md#L97).

* **MIMO, CDC-11, two destinations.** The same decoder completion toggle enters [two frame gates](../rtl/ofdm_mimo/user_slot_ofdm_mimo.v#L771) with [independent synchronizers](../rtl/ofdm_phy/ofdm_frame_gate.v#L121). They can observe completion a clock apart. The [packed FIFO](../rtl/ofdm_mimo/user_slot_ofdm_mimo.v#L863) uses channel 0 write enable for both channels. Synchronize completion once in the sample domain, distribute it to both gates and assert paired write validity and boundary alignment under varying clock phase and stalls.
* **Analyzer, CDC-1.** [The enable](../rtl/sa_fft/user_slot_sa_fft.v#L249) crosses directly from the AXI register to a single sample-clock flop that [gates FIFO writes](../rtl/sa_fft/user_slot_sa_fft.v#L333). Add a two-stage synchronizer and mark the chains with `ASYNC_REG`. Vivado also flagged the configuration toggle, heartbeat and FIFO-full chains for missing attributes. Verify configuration updates with stopped and restarting sample clocks.

These are structural risks. I did not observe a metastability failure. Save detailed reports for each routed profile and review custom findings separately from upstream DMA findings.

### 4. Analyzer snapshots and measurement limits

The [daemon](../target/sa_daemon.c#L455) reads sequence and bank separately and [accepts a one-commit change](../target/sa_daemon.c#L193). The [RTL switches the write bank at commit](../rtl/sa_fft/user_slot_sa_fft.v#L555). One commit can already leave metadata from a different frame or make the original bank writable during the copy. CRC computed afterward cannot detect a mixed snapshot. Bracket metadata and raw copy with equal sequence reads, retry on change and count rejected copies. Stress the reader with alternating tones and intentional delays across bank flips.

The [SA bench report](sa-fft-bench-report.md#L388) shows good utility for carrier position, relative channel power, burst timing and max hold. Integrated OFDM power differed by 0.88 dB in one comparison, while adjacent-channel power ratio was −18.4 dBc in PL and −34.7 dBc via libiio. Use simultaneous wideband IQ for spectral regrowth comparisons. A stitched sweep samples different times. Verify absolute levels against a calibrated reference.

The [VNA record](../../vna-sa/README.md#L317) supports relative tracking on a pad pair. For feedline and filter loss, capture thru/isolation and check a separate known attenuator. For antenna reflection use a bridge, short/open/load at the test plane and an independent check load. [S21 Touchstone export](../../vna-sa/pluto_vna_sa.py#L199) fills missing S11, S12 and S22 with zeros. Mark those entries as unmeasured or export only the measured trace to prevent use as a complete two-port model.

## Next two-board campaign

1. **Characterize first.** Use one source board and one analyzer board. Record waveform power, occupied bandwidth, peak reduction on/off, relative adjacent power and fixture losses. The analyzer replaces the OFDM RX slot. With two boards, run this phase separately from the video test.
2. **Return to SISO TX and dual RX.** Repeat the same source and measured input levels with SISO and MRC, each with and without application parity. Match offered load or record airtime. Exercise both branches and log idle noise, branch gains, acquisition failures, end-to-end delivery and latency.
3. **Run a measured fixed-site trial after bench acceptance.** Record actual distance, antenna geometry, interference, measured output and applicable operating permissions. Start with 2.5 MSPS BPSK and compare QPSK on the same path. Repeat at least three ten-minute runs per candidate and report the worst run.

The [field planner](../../ofdm-link/rf-demos/ofdm-ota/run_long_range_field.py#L161) predicts **−2.7 dB** margin at 1 km with its default 5 MSPS QPSK and 6 dBi antennas. With 14 dBi at each end, 1 dB total cable loss, 20 dB TX attenuation and assumed +2.5 dB combining gain, it predicts **+5.3 / +9.3 / +12.3 dB** for 5 MSPS QPSK, 2.5 MSPS QPSK and 2.5 MSPS BPSK respectively. Removing the assumed gain leaves BPSK at +9.8 dB. The [14.58 km calculation](../../ofdm-link/rf-demos/ofdm-ota/long_range_link_budget.py#L153) omits that 20 dB attenuation and assumes zero cable loss. Applying both gives about 1.30 km at 10 dB margin. These are model outputs. Verify output power and operating conditions independently. The runner can continue after an above-cap warning.

## Original regression record

| Local checks | Result |
|---|---|
| [XSim suites](../tests/sim/) | DFE 8/8, OFDM 24/24 including independent decode checks, MIMO 7/7, analyzer 8/8 |
| [VNA and SA](../../vna-sa/tests/) | 30/30 |
| [Standalone daemons](../../ofdm-link/rf-demos/standalone-node/test_standalone_daemon.py) | 13/13 |
| [OFDM host](../../ofdm-link/rf-demos/ofdm-ota/test_ofdm_ota.py#L162) | 27/28. The wrapper test expects ten role-specific scripts. The eleventh, `run-long-range-field.sh`, handles both roles. Test the paired wrappers and combined runner separately. |

The local tree includes untracked analyzer RTL, constraints, tests and field scripts. Preserve the reviewed source set with build identifiers and test results before trying to reproduce the work from a fresh checkout. Keep generated binaries and local build configuration out of version control.
