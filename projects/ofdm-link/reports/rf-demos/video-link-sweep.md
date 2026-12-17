# D1 — Choosing a long-range live video mode

16 December 2026 · Two-board conducted sweep complete · Continuous RF streaming and field distance pending

## Recommendation

Use **2.5 MSPS OFDM, BPSK rate 1/2, H.265 at 275 kbps, 1280×720 at 15 fps**.
Use the existing MPEG-TS transport with six data packets and three GF(256)
parity packets per block. Keep the one-second keyframe interval and SISO for
the single TX1 to RX1 cable. The runner's rate code is 6. The scaled PHY
delivers 0.75 Mbps. Its 14.352 ms send interval allows up to **419.18 kbps**
of TS with full groups. The live software run delivered 353.47 kbps, leaving
about 16% of that ceiling for variation. Padding and host scheduling can consume
the remaining capacity. Try QPSK rate 1/2 only where a sustained test shows
enough margin and more video bitrate is needed.

**920 MHz is the lead bench candidate.** It gave the most reliable recovery
at high attenuation in repeated paired tests. At 80 dB TX attenuation plus
the fixed pad, 920 MHz BPSK delivered five of five blocks and QPSK delivered
one. Keep 433.92 MHz as a second candidate if channel width, antennas and
operating permissions allow. At equal antenna gains its free-space loss is
about 6.5 dB lower than 920 MHz. Actual distance is still unmeasured.
Use a permitted channel with adequate bandwidth for any field trial.

## Two-board conducted comparison

The path was .201 TX1 through the 30 dB pad to .200 RX1 at 55 dB receiver
gain. The host generated and decoded real OFDM waveforms using the AD9361
sample interfaces. Each [sweep capture](assets/video-link-sweep/conducted.csv)
contained a cyclic BPSK group and a QPSK group with nine packets each.
The receiver searched one cycle (with a 16-sample boundary guard), filtered
for twin LTS peaks, verified FCS and matched unique payloads. Additional
samples let the decoder finish packets at the boundary. Candidate LTS
pairs can exceed the actual number of packets. Only unique matched packets
count. Each table cell combines four sample rates and both modulations.

| Center | Exact blocks at 45 dB TX attenuation | 55 dB | 65 dB | Correct packets across all settings |
|---|---:|---:|---:|---:|
| 433.92 MHz | 8/8 | 8/8 | 8/8 | 215/216 |
| 920 MHz | 8/8 | 8/8 | 8/8 | 215/216 |
| 2450 MHz | 6/8 | 0/8 | 0/8 | 72/216 |
| 5800 MHz | 2/8 | 0/8 | 0/8 | 25/216 |

The first two centers tied, so I repeated the narrowest mode at higher
attenuation. Each [paired test](assets/video-link-sweep/edge.csv) used the
same two groups for five captures. At 80 dB TX attenuation, 920 MHz BPSK
recovered 41/45 packets before parity and all five blocks after parity.
433.92 MHz BPSK recovered 20/45 packets and two blocks. The small samples
and non-monotonic changes between steps preclude an exact sensitivity claim.

![Paired cable tests near the recovery threshold](assets/video-link-sweep/edge.svg)

### Complete video transfers

The [two-second tests](assets/video-link-sweep/compare.jsonl) transferred all
15 blocks and 30 frames byte-for-byte at 70 dB TX attenuation for both lower
frequencies and both modulations. At 75 dB, 920 MHz BPSK lost one block
while QPSK delivered all 15. At 433.92 MHz BPSK delivered all 15 and QPSK
lost two. The [four-second follow-up](assets/video-link-sweep/longer.jsonl)
used 30 blocks and 60 frames per transfer.

| Center | TX attenuation | Modulation | Correct packets | Repaired blocks | Exact blocks | Decoded frames | SHA-256 match |
|---|---:|---|---:|---:|---:|---:|---|
| 920 MHz | 78 dB | BPSK | 257/270 | 5 | 30/30 | 60/60 | Yes |
| 920 MHz | 78 dB | QPSK | 262/270 | 6 | 30/30 | 60/60 | Yes |
| 433.92 MHz | 75 dB | BPSK | 253/270 | 12 | 30/30 | 60/60 | Yes |
| 920 MHz | 75 dB | BPSK | 270/270 | 0 | 30/30 | 60/60 | Yes |
| 920 MHz | 80 dB | BPSK | 264/270 | 5 | 30/30 | 60/60 | Yes |
| 920 MHz | 80 dB | QPSK | 103/270 | 4 | 4/30 | 2/60 | No |

The clip tests sent cyclic batches of up to 18 BPSK or 36 QPSK packets.
The host reassembled the known packet order from unique successful decodes
and checked SHA-256 and decoded frame count. The 920 MHz BPSK transfer at
78 dB took 16.73 seconds for four seconds of video. This is a file integrity
test. Sustained RF streaming requires continuous buffering or the FPGA modem.
Equal programmed attenuation leaves frequency-dependent front-end response,
interference and noise in the measurement. The pad and TX settings cannot be
converted directly to receiver sensitivity or kilometers.

## Paced live video through a simulated channel

Two 60-second runs used the live FFmpeg encoder, UDP sender, host waveform
generator and decoder, TCP receiver, block recovery and FFmpeg decoder on
localhost. Both used 2.5 MSPS, an 8 dB input SNR, 735 Hz carrier offset and
a −10 dB echo delayed by 0.8 µs. The application used its usual mode-specific
pacing and partial group flush, so total group counts differ.

| Metric | [BPSK 1/2](assets/video-link-sweep/live-6.json) | [QPSK 1/2](assets/video-link-sweep/live-12.json) |
|---|---:|---:|
| Rejected packets | 35 / 3,531 (0.99%) | 448 / 4,257 (10.52%) |
| Delivered / completed blocks | 392 / 392 | 465 / 473 |
| Blocks repaired by parity | 22 | 222 |
| Lost blocks | **0** | 8 |
| Decoded frames | 873 | 805 |
| Average decoded fps including startup | **14.55** | 13.41 |
| Longest observed frame gap | **306 ms** | 876 ms |
| 95th percentile block delivery | 98 ms | 61 ms |

One unfinished BPSK group at shutdown is excluded. Block delay runs from
scheduling a group to delivering the TS bytes, excluding camera and display
latency. The sample clip was scaled to 720p. Frame counts alone cannot measure
visible corruption, sharpness or glass-to-glass latency. One minute cannot
establish sustained field reliability.

## Physical board checks

Both boards initially advertised the same Ethernet MAC. Separate mDNS
names appeared once both Ethernet interfaces came up. I verified .200 over
its physical USB console, then gave its Ethernet interface a temporary,
locally administered address. Both boards used the same IIO serial string.
I confirmed separate network paths and the TX-to-RX signal with gain steps.
The receiver ran DFE v2.0 (0x00020001). The transmitter's SSH key also
differed from the saved pin, so the test used libiio directly. Neither
bitstream nor the pinned SSH records were changed.

* [Receiver tuning and capture](assets/video-link-sweep/rx_check.csv) passed
  16/16 combinations. For each frequency and rate, the RX LO, sample clock
  and analog filter readbacks matched. RX1 produced 65,536 analyzed complex
  samples at 55 dB gain after discarding the first 65,536. The recorded AC
  levels include any ambient signals, leakage and spurs. They cannot establish
  sensitivity, received video power or path loss.
* [Internal digital loopback](assets/video-link-sweep/digital_check.csv) passed
  8/8 combinations of rate and modulation. The host produced a nine-packet
  video block for each case. AD9361 digital loopback returned 1,769,472 complex
  samples with zero word errors. All 72 packets decoded and all eight blocks
  matched. The TX LO was powered down and both TX channels set to maximum
  attenuation. This checks DMA and digital sample integrity. It bypasses the
  analog RF path and uses the host codec, leaving the FPGA OFDM modem untested
  in this run.
* Restored and verified 2400 MHz LO, 30.72 MSPS, 18 MHz filters, slow-attack
  gain control, transmitter settings and loopback off.

## Controlled frequency and bandwidth sweep

The [full CSV](assets/video-link-sweep/sweep.csv) and [input summary](assets/video-link-sweep/summary.json)
cover 128 combinations and 50,688 packet trials. A six-second H.265 clip
produced 90 frames, 294,408 TS bytes and 44 blocks. An independent Python
reference decoder checked a clean generated packet of each modulation before
the channel sweep. The 99% occupied bandwidth estimate integrates the center
99% of baseband power from overlapping Hann-windowed spectra of nine packets.
The analog filter setting is a separate receiver parameter.

| Sample rate | BPSK 99% bandwidth | QPSK 99% bandwidth | AD9361 filter readback |
|---:|---:|---:|---:|
| 2.5 MSPS | 2.058 MHz | 2.057 MHz | 3.00 MHz |
| 5 MSPS | 4.116 MHz | 4.114 MHz | 5.75 MHz |
| 10 MSPS | 8.232 MHz | 8.228 MHz | 11.50 MHz |
| 20 MSPS | 16.465 MHz | 16.455 MHz | 18.00 MHz |

![Recovered blocks across modeled SNR, frequency, sample rate and modulation](assets/video-link-sweep/recovery.svg)

The model varies carrier offset by 0.3 ppm and adds Gaussian noise and one
echo with phase fixed within each group. Timing uses twin LTS peaks separated
by 64 samples in a known burst window. Wider sampling integrates more noise.
For the three plotted cases the SNR adjustment in dB is
−20 log10(f / 2450 MHz) − 10 log10(fs / 2.5 MSPS). The frequency term alone
adds 15.04 dB at 433.92 MHz and 8.51 dB at 920 MHz and costs 7.49 dB at
5800 MHz. These differences are assumptions of the propagation model.

The equal-received-power control removes the frequency term. At 9 dB and
2.5 MSPS **all four centers recovered the entire stream with both modulations**.
At 2450 MHz with a 6 dB reference, BPSK delivered 36/44 blocks and QPSK
delivered 2/44. Even BPSK lost video there. With a 9 dB reference at the same
center BPSK delivered 44/44 blocks at 2.5 MSPS and 35/44 at 5 MSPS. The
offline sweep leaves out real analog response, sample clock drift, continuous
acquisition, interference, mobility and antenna differences. Its rows reuse
paired noise and the same video for comparison.

## Existing conducted evidence and remaining gate

The [14 December cable measurements](long-range-modulation-review.md) used
2495 MHz, a 30 dB pad, 55 dB RX gain and 350 kbps H.265. The 10-minute BPSK
run at 2.5 MSPS with 70 dB TX attenuation logged 41,727/41,728 FCS passes,
8,820 decoded frames and zero dropped blocks. Treat the sum of pad and TX
attenuation as a relative bench setting. The historical [tone sweep](../../../fpga-platform/docs/sa-fft-bench-report.md)
also shows frequency-dependent gain. Neither dataset provides a calibrated
comparison of video range at the four centers above.

For a sustained on-FPGA test, verify the transmitter SSH fingerprint through
its console before deployment. Compare the same 275 kbps stream with matched
receiver input power using the intended volatile profiles. Check local
interference and both RF chains, particularly the large discrepancy between
2450 MHz here and the earlier 2495 MHz measurements. Repeat the weakest
passing point for at least ten minutes using the
[field acceptance criteria](long-range-ota-test-plan.md). Test the field
site separately before assigning a distance.

## Continuous FPGA 920 MHz streaming, 10-minute soak & dual-cable 1×2 MRC check

Follow-up conducted hardware tests exercised the continuous FPGA modem pair
(`ofdm_trx_siso` `0x00050002` on `.201` TX and `ofdm_rx_mimo` `0x00050103` on
`.200` RX; Dec 5 builds predating the uncommitted CDC RTL edits) over a
dual-cable bench setup:

* **Path 1:** `.201 TX1` → `30 dB` SMA attenuator → `.200 RX1`
* **Path 2:** `.201 TX2` → `20 dB` SMA attenuator → `.200 RX2` (kept muted at
  `-89.75 dB` during SISO hardware-TX runs; compensated by `+10 dB` TX2
  attenuation during 2R2T DMA tests)

### 30-second FPGA threshold sweep and 2.4 GHz diagnostic

All probes used 2.5 MSPS OFDM BPSK 1/2 (`rate=6`), 275 kbps H.265 1280×720 at
15 fps, SISO mode, 55 dB manual RX1 gain (`--no-rx1-whiten`), and hardware
Polar CFR.

| Center | TX atten | Total loss (incl. 30 dB pad) | Verdict | Decoded frames | Avg fps | FCS OK / bad | PER | FEC rec / drop | p95 block ms |
|---|---:|---:|---|---:|---:|---:|---:|---:|---:|
| 920 MHz | 60 dB | 90 dB | PASS | 418 | 11.52 | 1,777 / 0 | 0.000% | 0 / 0 | 100.18 |
| 920 MHz | 70 dB | 100 dB | PASS | 426 | 13.50 | 1,797 / 0 | 0.000% | 0 / 0 | 100.21 |
| 920 MHz | 75 dB | 105 dB | PASS | 424 | 13.43 | 1,792 / 0 | 0.000% | 0 / 0 | 100.17 |
| 920 MHz | 78 dB | 108 dB | PASS | 426 | 13.48 | 1,798 / 1 | 0.056% | 0 / 0 | 100.14 |
| 920 MHz | 80 dB | 110 dB | PASS | 424 | 13.44 | 1,709 / 87 | 4.844% | 50 / 0 | 114.91 |
| 2450 MHz (25 s) | 60 dB | 90 dB | FAIL | 0 | 0.00 | 562 / 842 | 59.972% | 20 / 144 | 216.37 |
| 2495 MHz (25 s) | 70 dB | 100 dB | PASS | 348 | 13.10 | 1,497 / 1 | 0.067% | 1 / 0 | 100.24 |

Testing the exact same FPGA modem at 2450 MHz vs 2495 MHz confirmed that the
2450 MHz degradation is real on-bench ISM/2.4 GHz interference or front-end
response rather than a host waveform artifact: 2450 MHz failed at 90 dB loss
(`59.97%` PER, 0 decoded frames), whereas 2495 MHz passed cleanly at 100 dB loss
(`0.067%` PER, 348 frames).

### 10-minute 920 MHz continuous FPGA soak (`tx-atten 78 dB`, 108 dB total loss)

Selected `78 dB` TX attenuation (`108 dB` total path loss, 2 dB below the
`80 dB` active-FEC regime) for a 600-second continuous soak with MP4 recording:

| Metric | Result | Artifact |
|---|---|---|
| Verdict / errors | **PASS** (`reasons=[]`, `cleanup_errors=[]`, `tx_send_errors=0`) | [summary.json](../../results/fpga-920mhz-soak-2026-12-16/soak-920mhz-bpsk-10min/summary.json) |
| TX packets / complete blocks | 34,750 / 3,861 | — |
| RX FCS OK / bad (PER) | 34,731 / 19 (**0.055%**) | [field-plot.png](../../results/fpga-920mhz-soak-2026-12-16/soak-920mhz-bpsk-10min/field-plot.png) |
| FEC blocks OK / recovered / dropped / missing / CRC err | 3,861 / 12 / **0** / **0** / **0** | — |
| Decoded frames / avg fps / live fps | 8,976 / **14.89** / 15.39 (346.44 kbps TS goodput) | [last-frame.png](../../results/fpga-920mhz-soak-2026-12-16/soak-920mhz-bpsk-10min/last-frame.png) |
| Recorded MP4 verification (`ffprobe`) | `hevc`, 1280×720, 599.67 s, 8,995 frames | [last-video.mp4](../../results/fpga-920mhz-soak-2026-12-16/soak-920mhz-bpsk-10min/last-video.mp4) |
| Max RX / decoded frame gap | 0.2462 s / 0.3574 s | — |
| Block latency (p95 / max) | 100.21 ms / 114.81 ms | — |
| RX clip counter | 21,622 (startup transient only; frozen from `t=4.8 s` to end) | [telemetry.csv](../../results/fpga-920mhz-soak-2026-12-16/soak-920mhz-bpsk-10min/telemetry.csv) |

### Conducted 920 MHz 2R2T SISO vs 1×2 MRC check

Because `ofdm_trx_siso` (`0x00050002`) only splices TX ch0 (`dac_data_i0/q0`) to
`user_slot_0` while TX ch1 connects directly to `tx_upack`, dual-cable 2R2T
diversity was exercised using non-cyclic 4-channel `libiio` TX DMA bursts on
`.201` (TX bypass, `1,152 B` BPSK 1/2 frames at 2.5 MSPS, `pad_samples=2048`,
55 dB manual RX0/RX1 gain, compensating Path 2's 20 dB pad with
`tx2_atten = tx1_atten + 10 dB`) into `.200` `ofdm_rx_mimo`:

| Case | Path 1 / Path 2 loss | SISO FCS OK/bad (PER) | 1×2 MRC FCS OK/bad (PER) | Reported MRC gain (`0xA8`) |
|---|---:|---:|---:|---:|
| TX1 only (isolation) | 95.0 / 109.75 dB | 20/0 (0.0%) | — | +0.00 dB |
| TX2 only (isolation) | 119.75 / 95.0 dB | 0/0 (`stf=0, lts=0`) | 20/0 (0.0%) | +23.25 dB |
| Matched 95 dB | 95.0 / 95.0 dB | 20/0 (0.0%) | 20/0 (0.0%) | +3.60 dB |
| Matched 105 dB | 105.0 / 105.0 dB | 50/0 (0.0%) | 50/0 (0.0%) | +3.63 dB |
| Matched 108 dB | 108.0 / 108.0 dB | 50/0 (0.0%) | 47/0 (0.0%, 3 missed LTS) | +3.41 dB |
| Matched 109.75 dB | 109.75 / 109.75 dB | 47/3 (6.0%) | 37/0 (0.0%, 13 missed LTS) | +3.70 dB |
| Deep fade on Path 1 | 113.0 / 108.0 dB | 3/46 (**93.88%**) | **50/0 (0.0%)** | **+6.19 dB** |

Results are saved in [mrc-920mhz-check.json](../../results/fpga-920mhz-soak-2026-12-16/mrc-920mhz-check.json)
(script: [run_920mhz_mrc_check.py](../../results/fpga-920mhz-soak-2026-12-16/run_920mhz_mrc_check.py)).
Note that an initial cyclic TX burst / `STAT_CTRL` clear sequence wedged
`gate_busy` (`0x5C[2]`) high on the Dec 5 pre-CDC-fix `ofdm_rx_mimo` bitstream
(cleared by reloading `.200` with `load-fpga.sh`), underscoring the need to
rebuild and close Vivado timing on the CDC-fixed RTL. Continuous standalone
hardware-TX 1×2 MRC requires splitting TX1 to RX1+RX2 or dual OTA antennas.

To observe live 920 MHz spectrum on screen during active FPGA streaming without
reconfiguring `ad9361-phy`, `projects/vna-sa/pluto_vna_sa.py` also gained a
read-only `--passive` SA mode (`31/31` unit tests passing in
`make -C projects/vna-sa test`).

### Remaining open items

* Rebuild and close Vivado timing for the uncommitted CDC fixes in `ofdm_rx_mimo`
  and `sa_fft`, then re-deploy and re-verify on both boards.
* Run a continuous standalone hardware-TX 1×2 MRC soak at 920 MHz (requires an
  RF splitter from TX1 to RX1+RX2 or dual OTA antennas).
* Measure calibrated TX connector launch power vs programmed attenuation at
  920 MHz, 2450 MHz, and 2495 MHz, and complete an outdoor line-of-sight trial
  before assigning field range.

## Repeat the software tests

Run from the repository root with FFmpeg, libx265, ffprobe, NumPy and the
project host PHY dependencies installed. The commands use no radio hardware.
Encoder versions, scheduling and the live session ID can change individual
results. The CSV records packet failures including missed synchronization.

```sh
cd projects/ofdm-link/rf-demos/ofdm-ota
export OPENBLAS_NUM_THREADS=1
out=../../results/video-link-repeat
python3 sweep_video_link.py --seconds 6 --jobs 4 --out "$out"
python3 replay_video_channel.py --rate 6 --seconds 60 --snr-db 8 --out "$out/live-6.json"
python3 replay_video_channel.py --rate 12 --seconds 60 --snr-db 8 --out "$out/live-12.json"
QT_QPA_PLATFORM=offscreen MPLBACKEND=Agg python3 -m unittest test_long_range_field test_ofdm_ota
```
