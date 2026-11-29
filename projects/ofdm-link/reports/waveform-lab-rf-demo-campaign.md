# Waveform-lab RF demo campaign

Date: 2026-11-27  
Bench: PlutoSky board 1 TX (`192.168.5.200`) -> PlutoSky board 2 RX (`192.168.5.201`), vendor firmware v0.38, 2.45 GHz ISM, short antenna separation.

## Objective

Exercise multiple distinct information-transmission methods over the real two-board RF link, using a common architecture: generate complex baseband waveforms offline, transmit them as IQ through board 1, capture real RF IQ at board 2, and decode/analyze offline. This complements the already completed real-time GNU Radio QPSK file-transfer and live-video demos.

Common settings unless otherwise noted: 1.024 Msps, 768 kHz analog bandwidth, 150 kHz complex-baseband offset, TX attenuation 10 dB, RX gain 35 dB, TX IIO buffer 262144 samples. The larger buffer was necessary because the host reaches the boards over WiFi; with the original 32768-sample buffer, short Morse dots could be missing because of TX underruns.

## Executive summary

| Demo | Information type | Result |
|---|---|---|
| OOK/CW Morse | text | PASS - decoded exactly `OFDM LINK` |
| AM audio | analog audio | PARTIAL - audible/structured modulation but low objective correlation (0.398) |
| NBFM audio | analog audio | PASS - correlation 0.9989 |
| 2-FSK telemetry | framed digital text with CRC | PASS - 31/31 frames CRC-OK, exact payload |
| BPSK burst | digital bits | PASS - 0/1024 bit errors |
| QPSK burst | digital bits | PASS - 0/2048 bit errors |
| 8-PSK burst | digital bits | PASS - 1/3072 bit errors |
| 16-QAM burst | digital bits | PASS - 0/4096 bit errors |
| Time-scaled 802.11a-style OFDM | framed digital text | PASS - 94/94 payload bytes exact |
| GNU Radio QPSK file transfer | file | PASS previously - byte-identical MP4 |
| GNU Radio QPSK live video | video | PASS previously - about 7.8-8.0 fps, median latency about 161-165 ms |

## Evidence locations

- Top-level evidence directory: `projects/ofdm-link/results/waveform-lab-2026-11-27/`
- Basic waveform summary: `basic-waveform-demos-summary.json`
- Modulation benchmark summary: `modulation-benchmark-summary.json`
- FSK sweep summary: `fsk-parameter-sweep-summary.json`
- OFDM summary: `ofdm-demo-summary.json`
- Scripts: `projects/ofdm-link/gnuradio/waveform-lab/`

Large `.cf32` captures are local evidence artifacts and should not be committed.

## 1. OOK/CW Morse text

Message: `OFDM LINK`, dot length 40 ms.

Final RF decode:

- decoded text: `OFDM LINK` exactly
- detected key-down events: 23
- envelope separation: low p30 about 0.000146, high p98 about 0.201

The first attempt decoded `OFDM L INK`. Investigation showed that the generated waveform was correct; the missing dots were caused by TX streaming underruns. Increasing the TX IIO buffer to 262144 samples produced the exact decode.

Evidence:

- `ook_morse-analysis/decode.json`
- `ook_morse-analysis/envelope.png`
- `ook_morse-analysis/rf-spectrogram.png`

## 2. AM audio

Test audio: a deterministic multi-note waveform, four seconds.

Final RF metric:

- normalized audio correlation peak: 0.398
- correlation lag: 34.02 ms

This is only a partial pass. The RF carrier and modulation are clearly visible, and the decoded audio is related to the reference, but the objective correlation is much lower than both loopback (about 1.0) and NBFM RF (0.9989). Envelope detection is sensitive to carrier DC removal, receiver nonlinearities, noise rectification, and amplitude compression. The result should be treated as a demonstration of AM transmission/reception, not as high-fidelity audio transfer.

Evidence:

- `am_audio-analysis/decode.json`
- `am_audio-analysis/audio-compare.png`
- `am_audio-analysis/rx-am.wav`
- `am_audio-analysis/rf-spectrogram.png`

## 3. NBFM audio

Same reference audio as AM.

Final RF metric:

- normalized audio correlation peak: 0.9989
- correlation lag: 41.42 ms

This is an excellent pass. FM is substantially more robust here because information is carried in instantaneous frequency rather than amplitude.

Evidence:

- `nbfm_audio-analysis/decode.json`
- `nbfm_audio-analysis/audio-compare.png`
- `nbfm_audio-analysis/rx-nbfm.wav`
- `nbfm_audio-analysis/rf-spectrogram.png`

## 4. 2-FSK telemetry

Payload:

`PLUTOSKY FSK TELEMETRY: TEMP=31.2C VOLT=5.02V SEQ=0001`

Frame format: alternating preamble, 32-bit sync word, byte length, payload, CRC32. Baseline: 8 kbps, 8 kHz deviation.

Final RF result:

- frames detected: 31
- frames CRC-OK: 31
- CRC-OK ratio: 100%
- unique payload exactly correct

This is the strongest simple low-complexity digital telemetry demo in the campaign.

Evidence:

- `fsk_text-analysis/decode.json`
- `fsk_text-analysis/rf-spectrogram.png`

## 5. PSK/QAM digital-burst modulation comparison

A custom coherent burst modem was implemented in `digital_burst_lab.py`:

- 64 ksym/s
- RRC pulse shaping, roll-off 0.35
- CW prefix for CFO estimation
- QPSK preamble for acquisition/timing
- periodic QPSK pilots for phase tracking
- 1024 data symbols per frame
- BER measured directly against deterministic transmitted bits
- EVM estimated from hard decisions

RF results at the common link settings:

| modulation | payload bits/frame | bit errors | measured BER | EVM RMS | EVM-based SNR |
|---|---:|---:|---:|---:|---:|
| BPSK | 1024 | 0 | 0 | 0.1635 | 15.73 dB |
| QPSK | 2048 | 0 | 0 | 0.1614 | 15.84 dB |
| 8-PSK | 3072 | 1 | 3.26e-4 | 0.1625 | 15.78 dB |
| 16-QAM | 4096 | 0 | 0 | 0.0684 | 23.30 dB |

Interpretation:

- All four constellations are usable on this short high-SNR bench link.
- Zero measured bit errors does not mean true BER is zero; it only means no errors were observed in the stated finite frame size.
- The result confirms the modulation-independent IQ architecture. It does not replace the more complete GNU Radio packet radio already used for file/video transfer.

Evidence:

- `pskmqam_bpsk-analysis/constellation.png`
- `pskmqam_qpsk-analysis/constellation.png`
- `pskmqam_8psk-analysis/constellation.png`
- `pskmqam_16qam-analysis/constellation.png`
- `modulation-benchmark-summary.json`

## 6. FSK parameter sweep

Baseline: 8 kbps, 8 kHz deviation, TX attenuation 10 dB, RX gain 35 dB. Each point used the same telemetry payload and CRC-OK ratio as the primary metric.

### Bit-rate sweep, deviation fixed at 8 kHz

| bit rate | detected | CRC-OK | ratio |
|---:|---:|---:|---:|
| 4 kbps | 12 | 11 | 91.7% |
| 8 kbps | 21 | 21 | 100% |
| 16 kbps | 35 | 35 | 100% |
| 32 kbps | 0 | 0 | 0% |

The 32 kbps failure should not be interpreted as a hard RF limitation. At that point the decoder has only two samples/bit after the current decimation chain and the fixed 45 kHz low-pass/acquisition design is no longer appropriate.

### Deviation sweep, bit rate fixed at 8 kbps

| deviation | detected | CRC-OK | ratio |
|---:|---:|---:|---:|
| 4 kHz | 21 | 21 | 100% |
| 8 kHz | 21 | 21 | 100% |
| 16 kHz | 17 | 17 | 100% |

### TX attenuation sweep

Note: attenuation 10 dB is represented by the baseline 8 kbps row (100%).

| TX attenuation | detected | CRC-OK | ratio |
|---:|---:|---:|---:|
| 20 dB | 21 | 19 | 90.5% |
| 30 dB | 21 | 14 | 66.7% |
| 40 dB | 21 | 2 | 9.5% |

This is a clear link-budget stress test: frame sync remains detectable even when most payloads fail CRC at 40 dB attenuation.

### RX gain sweep

| RX gain | detected | CRC-OK | ratio |
|---:|---:|---:|---:|
| 25 dB | 21 | 21 | 100% |
| 35 dB | 21 | 21 | 100% |
| 45 dB | 21 | 21 | 100% |

At this short distance, RX gain is not the limiting factor for FSK.

Evidence:

- `fsk-parameter-sweep.png`
- `fsk-parameter-sweep-summary.json`

## 7. Time-scaled 802.11a-style OFDM

This demo reused the validated 802.11a/g reference transmitter/receiver in `projects/ofdm-link/octave/`.

Method:

- generate a rate-6 Mbps 802.11a-style packet in sample-index space
- time-scale it by playing those samples at 1.024 Msps rather than 20 Msps
- resulting subcarrier spacing: about 16 kHz
- occupied bandwidth: about +/-416 kHz, within the +/-512 kHz complex Nyquist span
- centered at baseband DC; the 802.11a DC subcarrier is null
- payload: 94 bytes
- RX gain reduced to 15 dB to avoid OFDM PAPR clipping

Final RF decode:

- payload exact match: yes, 94/94 bytes
- decoded rate field: 6 Mbps
- SIGNAL parity: OK
- CFO estimate: -627.6 Hz
- Schmidl-Cox plateau length: 146 samples

Two integration problems were found and corrected during the experiment:

1. The capture runner initially hard-coded 1.024 Msps while the OFDM attempt assumed 2.048 Msps.
2. At 2.048 Msps the IQ streaming rate over the host-WiFi path was high enough to cause TX underruns and destroy the STF periodic structure. The successful run used 1.024 Msps.
3. The continuous-capture receiver needed longest-plateau packet detection rather than first-threshold-crossing detection to avoid startup transients.

This is a real over-air OFDM payload transfer, but it is not yet a full 20 MHz 802.11a waveform. It is a time-scaled physical-layer demonstration using the validated 802.11a structure.

Evidence:

- `ofdm_80211a_scaled-analysis/decode.json`
- `ofdm_80211a_scaled-analysis/rf-spectrogram.png`
- `ofdm-demo-summary.json`

## Operational lessons

1. TX buffering matters. For file-based continuous IQ streaming over the current host-WiFi path, a 262144-sample IIO buffer was much more robust than 32768.
2. High sample-rate streaming is the bottleneck. 1.024 Msps was substantially more reliable than 2.048 Msps over the bench network path.
3. OFDM requires headroom. High PAPR makes gain/clipping control more important than for constant-envelope FM/FSK.
4. Offline decoding is effective for waveform comparison because one IQ capture can be analyzed repeatedly while decoder assumptions are corrected.
5. CRC frames are essential for meaningful digital telemetry metrics; audio correlation and BER measure different layers and should not be compared directly.

## Reproduction commands

```bash
# Basic OOK/AM/NBFM/FSK demos
python3 projects/ofdm-link/gnuradio/waveform-lab/run_basic_waveform_demos.py

# BPSK/QPSK/8PSK/16QAM burst comparison
python3 projects/ofdm-link/gnuradio/waveform-lab/run_modulation_benchmark.py

# FSK parameter sweep
python3 projects/ofdm-link/gnuradio/waveform-lab/run_fsk_parameter_sweep.py

# Time-scaled OFDM demo
python3 projects/ofdm-link/gnuradio/waveform-lab/run_ofdm_demo.py \
  --sample-rate 1024000 --bandwidth 1100000 --rx-gain 15
```

