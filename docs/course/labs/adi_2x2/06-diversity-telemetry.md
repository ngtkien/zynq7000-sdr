# Diversity telemetry

ADI image. A short OFDM burst on one transmitter, received on both chains, on a 2.4 GHz bench channel. This is the bench exercise that stands in for a diversity link.

## Purpose

See the same burst on RX1 and RX2, and compare the two received powers and constellations.

## What you need

- One ZedBoard + FMCOMMS3 on `projects/fmcomms2/zed`.
- Two receive antennas, or a cable into one receiver and an antenna on the other. Stay on the bench. This lab does not use 5.9 GHz, a flight controller, or a long-range command link.
- The QPSK-OFDM symbol from [01-wideband-ofdm.md](01-wideband-ofdm.md).

## Signal and radio settings

| Setting | Value |
|---------|-------|
| `tx_enabled_channels` | `[0]` |
| `rx_enabled_channels` | `[0, 1]` |
| `tx_lo`, `rx_lo` | 2437000000 |
| `sample_rate` | 30720000 |
| RF bandwidth | 20000000 |
| TX gain | −30 dB on channel 0 |
| RX gain mode | `slow_attack` on both receivers |
| `tx_cyclic_buffer` | `False` |
| Burst | 8 OFDM symbols, then zeros |

## Steps

1. Build 8 symbols and transmit once on TX1 only: `sdr.tx(burst)`.
2. Capture both receivers. Save:

```text
output/course/adi_2x2/06-diversity-telemetry-rx0.npy
output/course/adi_2x2/06-diversity-telemetry-rx1.npy
```

3. Measure mean power on each file over the samples where the burst is present: `mean(abs(x)**2)`.
4. Demodulate each chain and plot the two constellations on one figure.
5. If you can move one antenna a few centimetres, take a second pair of files and a second row. Keep the first pair as the report plot unless the second pair shows a clearer power difference.

## Data to collect

At least one row, lab `adi_2x2/06-diversity-telemetry`, bench channel 6, both receiver files named. Write the two powers in the report even though the CSV has a single IQ-file column; put both paths in that column.

## Expected result

Both receivers contain the burst. The powers differ when the antennas see different paths. Each constellation is QPSK, with more scatter on the weaker chain.

## Compare with

[02-csi-iq-constellation.md](02-csi-iq-constellation.md), which drives both transmitters. This lab drives one transmitter so the two receivers are two views of one signal.

## Report questions

- What is the power ratio of RX1 to RX2 over the burst, in dB?
- Did both constellations lock, or did one chain fall apart?
- What did you deliberately leave out of this bench setup?
