# Wi-Fi 6 waveform

ADI image. A 20 MHz teaching waveform that uses the 802.11ax subcarrier spacing and a 1024-QAM constellation. A second step splits the subcarriers across the two transmitters. This is not an 802.11ax MAC.

## Purpose

Show a 256-point OFDM symbol at 78.125 kHz spacing with 1024-QAM, then send one group of subcarriers on each transmitter as a two-user OFDMA sketch.

## What you need

- One ZedBoard + FMCOMMS3 on `projects/fmcomms2/zed`.
- NumPy and `pyadi-iio`.
- The report section "What the hardware cannot do" filled in from the list at the end of this file.

## Signal and radio settings

A 20 MHz 802.11ax channel uses a 256-point FFT and a subcarrier spacing of 78.125 kHz, because 256 × 78.125 kHz = 20 MHz.

| Setting | Value |
|---------|-------|
| `sample_rate` | 20000000 |
| `rx_rf_bandwidth`, `tx_rf_bandwidth` | 18000000 |
| `tx_lo`, `rx_lo` | 2437000000 |
| Channels | `[0, 1]` |
| TX gain, RX gain mode | −30 dB, `slow_attack` |
| FFT | 256 |
| Cyclic prefix | 64 samples (one quarter of the FFT, a teaching choice) |
| Constellation | 1024-QAM on the occupied data bins |
| Occupied bins | −122..−2 and 2..122. Leave the center bins and the outer guard bins empty |
| Step 1 | Both transmitters send the full symbol |
| Step 2 | TX1 sends bins −122..−2. TX2 sends bins 2..122. The other bins are zero on that transmitter |

There is no trigger frame, no MU-MIMO, and no 80 or 160 MHz channel. The AD9361 analog bandwidth stops at 56 MHz. The openwifi image in this tree is Wi-Fi 4 only.

Reference implementation (optional): `wifi6-zed-lab/scripts/lab07_tx_full.py` and `lab07_tx_ofdma_split.py` in the gitignored satellite repo at the notebook root.

## Steps

1. Build 16 symbols of 1024-QAM on the occupied bins. Scale the time-domain waveform to about 2^14.
2. Transmit the same waveform on both chains with `tx_cyclic_buffer = True`. Save:

```text
output/course/adi_2x2/07-wifi6-waveform-full-rx0.npy
output/course/adi_2x2/07-wifi6-waveform-full-rx1.npy
```

3. Rebuild the waveform as two arrays. TX1 holds only the negative bins. TX2 holds only the positive bins. Transmit `sdr.tx([iq_lo, iq_hi])`. Save:

```text
output/course/adi_2x2/07-wifi6-waveform-ofdma-rx0.npy
output/course/adi_2x2/07-wifi6-waveform-ofdma-rx1.npy
```

4. FFT one symbol from each capture. Plot the 1024-QAM constellation for step 1, and plot the spectrum of step 2 so the two halves are visible.
5. Measure the subcarrier spacing from the FFT bin width: sample rate / 256.

## Data to collect

Two rows, `full` and `ofdma`. Constellation column `1024-QAM`. FFT 256. Subcarrier spacing 78125 Hz. Each file is `complex64`.

## Expected result

Step 1 shows a dense 1024-QAM cloud, which needs a cleaner path than QPSK; a cable is the right first try. Step 2 shows energy on the low bins from one transmitter and the high bins from the other. The symbol is 20 MHz wide.

## Compare with

[01-wideband-ofdm.md](01-wideband-ofdm.md) (QPSK, 64-point FFT, 480 kHz spacing) and [openwifi/01-wifi4.md](../openwifi/01-wifi4.md) (a real Wi-Fi 4 MAC).

## Report questions

- What is 256 × 78.125 kHz?
- In step 2, which transmitter owned the negative bins?
- Which of these are absent from this lab: a trigger frame, MU-MIMO, an 80 MHz channel, an 802.11ax MAC?

## What the hardware cannot do

Write this into the report. The waveform stays inside 20 MHz. The analog bandwidth of the AD9361 stops at 56 MHz, so an 80 or 160 MHz 802.11ax channel does not fit. openwifi in this tree is 802.11a/g/n. Nothing in this lab replies to a trigger frame or separates users by a MAC.
