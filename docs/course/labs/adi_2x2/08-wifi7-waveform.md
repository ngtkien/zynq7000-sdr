# Wi-Fi 7 waveform

ADI image. The same 20 MHz grid as the Wi-Fi 6 lab, with a 4096-QAM constellation, plus both local oscillators tuned to two bench frequencies. That is the multi-link idea this radio can show.

## Purpose

Send a 4096-QAM OFDM symbol on the 78.125 kHz grid, and use the two AD9361 synthesizers at two frequencies at the same time.

## What you need

- One ZedBoard + FMCOMMS3 on `projects/fmcomms2/zed`.
- Lab [07-wifi6-waveform.md](07-wifi6-waveform.md) already run, so the 256-point grid is familiar.
- A cable. 4096-QAM will not close on a casual antenna path.

## Signal and radio settings

| Setting | Value |
|---------|-------|
| `sample_rate` | 20000000 |
| RF bandwidth | 18000000 |
| FFT, cyclic prefix | 256, 64 samples |
| Subcarrier spacing | 78125 Hz |
| Occupied bins | −122..−2 and 2..122 |
| Constellation | 4096-QAM |
| `tx_lo` | 2437000000 |
| `rx_lo` | 2442000000 |
| Channels, gain | both chains, TX −30 dB, RX `slow_attack` |

The grid is the lab 07 grid: 256 bins at 78.125 kHz, which is 20 MHz. 4096-QAM puts 12 bits on each data bin. The two LOs are 5 MHz apart, both in the 2.4 GHz bench band, so the offset still falls inside this 20 MHz sample clock. A real 802.11be link uses 320 MHz channels and multi-link operation across bands. This chip does not do that. The two synthesizers are the stand-in: one transmit frequency and one receive frequency, active together.

## Steps

1. Build the 4096-QAM symbols on the lab 07 bin map. Scale to about 2^14.
2. Set the two LOs from the table. Print both.
3. Transmit on both channels. For the constellation capture, set `rx_lo` equal to `tx_lo` (2437000000) and save the first pair. Then set `rx_lo` to 2442000000 and save a second pair whose periodogram shows the 5 MHz offset. Say which pair is which in the two rows.

```text
output/course/adi_2x2/08-wifi7-waveform-same-lo-rx0.npy
output/course/adi_2x2/08-wifi7-waveform-same-lo-rx1.npy
output/course/adi_2x2/08-wifi7-waveform-split-lo-rx0.npy
output/course/adi_2x2/08-wifi7-waveform-split-lo-rx1.npy
```

4. From the same-LO capture, FFT one symbol and plot the constellation.
5. From the split-LO capture, plot the periodogram and mark the 5 MHz offset.

## Data to collect

Two rows. Constellation column `4096-QAM`. Record both LO values on each row. The same-LO row has equal LOs. The split-LO row has the 5 MHz gap.

## Expected result

With the LOs equal, the plot is a very dense square constellation, easy to smear with a few degrees of phase noise or a slightly hot gain. Lower the TX gain another 6 dB if the cloud clips. With the LOs split, the energy moves off the center of the receiver plot by about 5 MHz. That offset is the two-frequency demonstration.

## Compare with

[07-wifi6-waveform.md](07-wifi6-waveform.md) (1024-QAM, both LOs together) and [04-split-los.md](04-split-los.md) (QPSK, LOs 10 MHz apart).

## Report questions

- How many bits does one 4096-QAM data bin carry, and how many does one 1024-QAM bin carry?
- What is the difference `rx_lo - tx_lo` on the split row, and where did the periodogram peak sit?
- What channel width and what kind of multi-link does 802.11be use that this capture does not?

## What the hardware cannot do

Write this into the report. The grid is 20 MHz. A 320 MHz 802.11be channel does not fit in a 56 MHz analog bandwidth. The two local oscillators can sit on two bench frequencies at once; they are not two Wi-Fi links in two bands, and they do not negotiate multi-link operation. openwifi in this tree remains Wi-Fi 4.
