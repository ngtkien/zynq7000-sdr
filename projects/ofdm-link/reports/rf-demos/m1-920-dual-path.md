# M1 — 920 MHz dual-path video bench

**2026-12-17 · Partial · Long-range video**

## Goal

Verify both cable paths and establish whether one coded 720p stream survives a weak or missing branch. Use Alamouti transmit diversity for reliability. Compare against SISO with matched total power before selecting a field mode.

## Conducted measurements

TX1 on .201 fed RX1 on .200 through 30 dB and coax. TX2 fed RX2 through 20 dB and coax. Both receivers used 55 dB manual gain at 920 MHz, 2.5 MSPS and 3 MHz RF bandwidth. Levels are mean AC power relative to ADC full scale. They are uncalibrated in dBm.

Increasing TX1 power by 10 dB raised RX1 by 10.14 dB while RX2 changed by 0.02 dB. A separate TX2 tone measured −22.52 dBFS on RX2 and −53.01 dBFS total power on RX1. See [TX1 isolation](assets/m1-920/tx1-isolation.csv).

TX1 was running the autonomous FPGA SISO video loop. TX2 carried branch B of a host-generated Alamouti video block. Each receiver decoded its own signal independently during simultaneous transmission.

| TX1 / TX2 attenuation (dB) | RX1 / RX2 (dBFS) | Absolute difference (dB) | TX1 valid / detected | TX2 exact packets |
|---|---|---|---|---|
| 60 / 70 | −29.60 / −27.34 | 2.26 | 8/8 | 9/9 |
| 60 / 72 | −29.65 / −29.50 | 0.15 | 8/8 | 9/9 |
| 65 / 77 | −34.57 / −34.51 | 0.06 | 8/8 | 9/9 |
| 70 / 82 | −39.55 / −39.30 | 0.25 | 8/8 | 9/9 |

[Packet and EVM measurements](assets/m1-920/two-path.csv) show byte-exact TX2 video block recovery in all four captures. TX1 counts cover detected packets only. These short captures do not establish continuous delivery or diversity gain. The 12 dB offset applies to the two different waveforms. For equal synchronized waveforms start with 60 / 70 dB to compensate for the pad difference, then measure branch power again.

## Synchronized 2×2 hardware test

The Digilent serial console confirmed the TX address and SSH fingerprint. After stopping the autonomous loop, the host sent both Alamouti branches from one cyclic four-lane DMA buffer through the SISO bitstream in bypass mode. The host decoded both RX channels. Each capture contained one nine-packet BPSK 1/2 video block with six data packets and three parity packets. In single-branch trials the other branch carried zeros at maximum attenuation.

| TX1 / TX2 attenuation (dB) | TX1 alone EVM (dB) | TX2 alone EVM (dB) | Both EVM (dB) | Exact packets across three trials |
|---|---|---|---|---|
| 60 / 70 | −20.21 | −19.91 | −23.29 | 27/27 |
| 65 / 75 | −18.14 | −18.11 | −20.49 | 27/27 |
| 70 / 80 | −13.57 | −13.50 | −16.31 | 27/27 |
| 75 / 85 | −8.91 | −9.30 | −12.08 | 27/27 |
| 79 / 89 | −5.41 | −5.04 | −8.41 | 27/27 |

The [synchronized sweep](assets/m1-920/paired.csv) recovered 15/15 blocks, including 45/45 exact packets with both branches active. The table gives median packet EVM per capture. Each active branch retained its power setting, so the improvement includes extra received power. The measurements do not establish equal-power diversity gain or outdoor range. RX2 was about 1 dB stronger with the nominal 10 dB pad correction.

### Video clip over both cables

At **70 / 81 dB TX attenuation**, the [15 clip captures](assets/m1-920/clip.csv) averaged −38.40 / −38.37 dBFS, with at most 0.07 dB difference within a capture. Use this setting for the current two cables and matched waveforms. The host recovered all 135 unique packets and all 15 blocks of a two-second H.265 720p15 clip. Source and received transport streams each contained 100,204 bytes and decoded to 30 frames. Both SHA-256 hashes were `1883806f5d0ff89308d0a95033a52aae499e30e52da57a4968af5c4db5fb8d09`.

The encoder upscaled the [640×360 source](../../../samples/README.md) to 720p. The burst loop took 11.85 seconds including DMA setup, captures and host processing. This proves clip integrity over synchronized RF. Live 15 fps streaming remains open.

## Software verification

The host modem batches FFTs and optionally tracks phase from pilots before Alamouti combining. Three independent Octave vectors at nominal 6, 24 and 54 Mbps decoded byte for byte. Replay used H.265 at 275 kbps, 1280×720 at 15 fps, BPSK 1/2 at 2.5 MSPS, six data packets plus three parity packets and 276 Hz carrier offset.

| Software run | Frames | Mean fps | Longest frame gap | Block latency p95 | Recovered blocks / complete blocks sent |
|---|---|---|---|---|---|
| [SISO, 9 dB SNR, 600 s](assets/m1-920/offline-600s.json) | 8,968 | 14.95 | 300.4 ms | 94.48 ms | 3,858 / 3,857 |
| [Alamouti, 12 dB per branch, 60 s](assets/m1-920/alamouti-60s.json) | 876 | 14.60 | 327.9 ms | 99.77 ms | 393 / 393 |

SISO repaired 41 blocks. The last block decoded before its final parity packets were sent. The Alamouti run ended with one partially transmitted block. Both runs reported zero dropped blocks and zero block CRC errors. Latency covers block delivery only. SISO used an echo channel and Alamouti used balanced diagonal paths with independent noise. The different models and SNRs preclude a gain comparison.

A separate [offline branch-loss test](assets/m1-920/imbalance.csv) replayed the same nine-packet block five times per condition with independent noise, 276 Hz offset and six samples of relative delay. At 9 and 12 dB unfaded branch SNR, adding 0, 10 or 60 dB loss on either branch yielded 450/450 exact packets and 50/50 exact blocks. This burst decoder searches both branches for a training pair and retries timing offsets. The result covers one repeated payload and does not measure live video reliability.

The paced replay now accepts a training pair on either branch. With 9 dB per branch before an extra 60 dB loss on [RX1](assets/m1-920/fade1.json) or [RX2](assets/m1-920/fade2.json), each 10-second run recovered all 68 complete blocks and decoded 123 frames. The RX1-loss run rejected two packets and the RX2-loss run rejected none. Each ended with a partial block and averaged 12.28 fps, below the 14 fps goal. These short checks do not satisfy the ten-minute gate. Add `--fade-db 60 0` or `--fade-db 0 60` to the Alamouti command and use `--snr-db 9 --seconds 10` to repeat them.

Extending both simulations to 60 seconds yielded 876 frames at 14.60 fps and 393 decoded blocks with zero drops in each run. With [RX1 attenuated](assets/m1-920/fade1-60s.json) the receiver rejected 12 packets and the longest frame gap was 265 ms. With [RX2 attenuated](assets/m1-920/fade2-60s.json) it rejected four packets and the longest gap was 267.2 ms. These tests used independent noise and no cross paths.

Run from the repository root. The plan command only prints the SISO baseline.

```sh
cd projects/ofdm-link/rf-demos/ofdm-ota
python3 run_long_range_field.py --m1-bench --plan-only
python3 replay_video_channel.py --seconds 600 --rate 6 --center-mhz 920 --snr-db 9 --out /tmp/siso.json
python3 m1_bench.py --score /tmp/siso.json
python3 replay_video_channel.py --alamouti --seconds 60 --rate 6 --center-mhz 920 --snr-db 12 --out /tmp/alamouti.json
```

## Acceptance and next steps

- Both cables passed independent, synchronized and single-branch recovery tests. Software SISO passed the 600-second gate.
- The integrated FPGA Alamouti transmitter (`ofdm_tx_mimo` `0x00060004`) subsequently passed dual-branch, TX1-only, TX2-only, Polar CFR, 60-second, and 600-second continuous 720p15 hardware streaming gates (`8,971` frames, `14.89 fps`, `34,729/34,729` FCS-OK, `0` dropped blocks, `0` underruns) against `ofdm_rx_mimo` (`0x00050103`). See [the FPGA Alamouti TX report](../../../fpga-platform/docs/alamouti-tx.md#conducted-22-hardware-validation).
- Repeat at matched total power against SISO and test asymmetric fading on hardware before field evaluation.
