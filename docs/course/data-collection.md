# Data collection

Every capture writes one row before you leave the bench. Use a local CSV at `output/course/captures.csv`, or the same columns on paper. Git ignores `output/`, so the CSV and the IQ files stay on the machine that took them.

## Columns

| Column | What to write |
|--------|----------------|
| date | Day of the capture |
| lab | Lab file name, such as `adi_2x2/01-wideband-ofdm` |
| fpga_image | `fmcomms2/zed` or `zed_fmcs2` |
| tx_lo_hz | Transmitter local oscillator |
| rx_lo_hz | Receiver local oscillator |
| sample_rate_hz | `sample_rate` read back from the radio, or the openwifi channel width |
| rf_bandwidth_hz | Analog bandwidth read back, when the image exposes it |
| tx_gain_db | TX hardware gain |
| rx_gain_mode | `slow_attack`, `fast_attack`, `manual`, or the openwifi AGC |
| channels | Enabled TX and RX indexes |
| fft_size | OFDM FFT length, or blank for a MAC-only lab |
| subcarrier_spacing_hz | Sample rate divided by the FFT length |
| constellation | `QPSK`, `1024-QAM`, `4096-QAM`, or `802.11a/g/n` |
| cyclic_prefix | Samples, or blank |
| link | `cable` or `antenna` |
| distance_m | Blank on a cable. Distance when the path is over the air |
| bench_channel | 2.4 GHz channel number, or the openwifi channel in the config you ran |
| iq_file | Path under `output/course/` and the length in samples or seconds |

## IQ files

ADI captures are NumPy `.npy`, dtype `complex64`, one file per receiver chain. With both channels enabled, `sdr.rx()` returns a list of two arrays. Save them separately:

```text
output/course/adi_2x2/01-wideband-ofdm-rx0.npy
output/course/adi_2x2/01-wideband-ofdm-rx1.npy
```

Record the array shape in the lab notes (`rx_buffer_size` samples, complex). Plots in the report are made from these files. The report quotes the row above so the capture can be repeated without the binary.

openwifi side-channel logs (`iq.txt`, `side_info.txt`) are copied to `output/course/openwifi/` and named in the same row. They are one spatial stream.

Audio or video from the two-board lab is saved next to the IQ files. Record the file name and the duration.

## Row the report can quote

```text
date, lab, fpga_image, tx_lo_hz, rx_lo_hz, sample_rate_hz, rf_bandwidth_hz,
tx_gain_db, rx_gain_mode, channels, fft_size, subcarrier_spacing_hz,
constellation, cyclic_prefix, link, distance_m, bench_channel, iq_file
```
