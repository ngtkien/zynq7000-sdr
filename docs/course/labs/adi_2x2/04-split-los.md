# Split local oscillators

ADI image. The AD9361 has a transmit synthesizer and a receive synthesizer. This lab tunes them apart.

## Purpose

Set `tx_lo` and `rx_lo` to different frequencies and show both synthesizers at once, in the printed values and in the receiver spectrum.

## What you need

- One ZedBoard + FMCOMMS3 on `projects/fmcomms2/zed`.
- The QPSK-OFDM waveform from [01-wideband-ofdm.md](01-wideband-ofdm.md).
- `pyadi-iio` and SciPy (`signal.periodogram`), as in `ad9361_example.py`.

## Signal and radio settings

| Setting | Value |
|---------|-------|
| Channels | `[0, 1]` on TX and RX |
| `tx_lo` | 2437000000 |
| `rx_lo` | 2447000000 |
| `sample_rate` | 30720000 |
| RF bandwidth | 20000000 on TX and RX |
| TX gain, RX gain mode | −30 dB, `slow_attack` |
| Waveform | The lab 01 OFDM burst, cyclic buffer on |

The two LOs differ by 10 MHz. Both frequencies are in the 2.4 GHz bench band.

## Steps

1. Apply the table. Read the properties back and print them.

```python
print(sdr.tx_lo, sdr.rx_lo)
```

2. Transmit the lab 01 waveform on both channels.
3. Capture both receivers to:

```text
output/course/adi_2x2/04-split-los-rx0.npy
output/course/adi_2x2/04-split-los-rx1.npy
```

4. Plot a periodogram of RX1. Mark 0 Hz (the RX LO) and mark −10 MHz (the TX LO as seen by this receiver).
5. Repeat one capture with both LOs set back to 2437000000, long enough to see the periodogram move, and say so in the row's notes. Keep the split-LO files as the saved capture.

## Data to collect

One row with the two different LO values. Files are `complex64`, length `rx_buffer_size` (4096 if you kept the lab 01 size).

## Expected result

The printed LOs differ by 10 MHz. The OFDM energy sits about 10 MHz off the center of the RX periodogram. With the LOs set equal again, that energy moves back to the middle of the plot.

## Compare with

[01-wideband-ofdm.md](01-wideband-ofdm.md), which uses one frequency for both synthesizers. [08-wifi7-waveform.md](08-wifi7-waveform.md) uses the two LOs again, as a two-frequency stand-in.

## Report questions

- What did `tx_lo` and `rx_lo` read back?
- Where is the periodogram peak relative to the RX LO, in hertz?
- What happens to that peak when you set the two LOs equal?
