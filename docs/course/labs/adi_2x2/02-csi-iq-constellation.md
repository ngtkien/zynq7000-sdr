# 2x2 CSI, IQ, and constellation

ADI image. The four channel estimates are computed in Python from the capture. `side_info_display.py` reads one openwifi equalizer and cannot produce this picture.

## Purpose

From one capture, show IQ versus time on both receivers, a constellation on each chain, and the four per-subcarrier channel traces H11, H21, H12, H22.

## What you need

- The same board and ADI `fmcomms2/zed` image as [01-wideband-ofdm.md](01-wideband-ofdm.md).
- The wideband OFDM transmitter, with one change: the two transmitters use orthogonal pilots so the four paths can be separated.
- NumPy. No openwifi side-channel driver.

## Signal and radio settings

Use the radio table in lab 01. Change only the pilots.

| Item | Value |
|------|-------|
| FFT, cyclic prefix, data | 64, 16 samples, QPSK on the data bins, same as lab 01 |
| Even symbols | TX1 sends the known pilot on bins ±7 and ±21. TX2 sends zeros on those bins |
| Odd symbols | TX2 sends the known pilot. TX1 sends zeros on those bins |
| Data bins | The same QPSK payload on both transmitters, every symbol |
| Capture | `rx_buffer_size` 8192 so the file holds both even and odd symbols |

H11 is RX1 ÷ TX1 pilot, H21 is RX2 ÷ TX1 pilot, on even symbols. H12 is RX1 ÷ TX2 pilot, H22 is RX2 ÷ TX2 pilot, on odd symbols. Each trace is one complex value per pilot bin. That is a channel estimate. It is not the openwifi side-channel record.

## Steps

1. Build the even and odd symbols, concatenate them, and transmit with `sdr.tx([iq_tx1, iq_tx2])` and `tx_cyclic_buffer = True`.
2. Save both receivers:

```python
rx0, rx1 = sdr.rx()
np.save("output/course/adi_2x2/02-csi-iq-constellation-rx0.npy", np.asarray(rx0, dtype=np.complex64))
np.save("output/course/adi_2x2/02-csi-iq-constellation-rx1.npy", np.asarray(rx1, dtype=np.complex64))
```

3. Plot IQ versus time for each file, a few hundred samples.
4. Find the symbol boundary (the cyclic prefix repeats the end of the symbol). FFT each symbol.
5. Plot the data-bin constellation for RX1 and for RX2.
6. Divide the pilot bins by the known pilot symbol. Average the even symbols into H11 and H21, and the odd symbols into H12 and H22. Plot magnitude versus subcarrier index for all four.

## Data to collect

One row, lab `adi_2x2/02-csi-iq-constellation`. Two `complex64` files, each of length 8192. Write the pilot bin list and which symbols were even.

## Expected result

Four magnitude traces, one per path. On a cable, H11 and H22 are the stronger direct paths when TX1 is cabled to RX1 and TX2 to RX2. A crossed cable swaps that. The constellations are two clouds, one per receiver, after the FFT.

## Compare with

[openwifi/02-csi-iq-constellation.md](../openwifi/02-csi-iq-constellation.md). That viewer is one stream: one frequency-offset trace, one channel response, one equalizer constellation. This lab has four channel traces because both transmitters and both receivers are on.

## Report questions

- Which symbol times did you use for H11, and which for H12?
- What is the shape of each saved array?
- On your cable plant, which of the four traces is the strongest, and which bin did you read that from?
