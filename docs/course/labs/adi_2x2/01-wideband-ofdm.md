# Wideband OFDM

ADI image, both chains. This is the first lab in `adi_2x2`.

## Purpose

Send one QPSK-OFDM waveform on both transmitters at a sample rate above a 20 MHz Wi-Fi channel, and plot both receivers as IQ versus time and as a constellation.

## What you need

- ZedBoard + FMCOMMS3, FPGA image from `repos/analogdevicesinc/hdl/projects/fmcomms2/zed`. This image does not bring up `sdr0`.
- A host with `pyadi-iio`, NumPy, and Matplotlib. Start from `repos/analogdevicesinc/pyadi-iio/examples/ad9361_example.py`.
- A cable from TX to RX, or a short antenna on the bench. Keep the TX gain at −30 dB.
- Class reference: `docs/wiki/analog/2x2/github.io/adi.ad936x.html`. Buffer reference: `docs/wiki/analog/2x2/github.io/pyadi-buffers.html`.

## Signal and radio settings

| Setting | Value |
|---------|-------|
| `rx_enabled_channels`, `tx_enabled_channels` | `[0, 1]` |
| `tx_lo`, `rx_lo` | 2437000000 |
| `sample_rate` | 30720000 |
| `rx_rf_bandwidth`, `tx_rf_bandwidth` | 20000000 |
| `tx_hardwaregain_chan0`, `tx_hardwaregain_chan1` | −30 |
| `gain_control_mode_chan0`, `gain_control_mode_chan1` | `slow_attack` |
| `tx_cyclic_buffer` | `True` |
| `rx_buffer_size` | 4096 |
| FFT | 64 |
| Cyclic prefix | 16 samples |
| Data | QPSK on bins −26..−1 and 1..26, skipping 0, ±7, and ±21 |
| Pilots | Bins ±7 and ±21, known QPSK symbols, same on both transmitters |

Subcarrier spacing is 30.72e6 / 64 = 480 kHz. The occupied width is about 26 × 480 kHz × 2 ≈ 25 MHz of bins inside a 30.72 MHz sample clock. This is a NumPy waveform. It is not an 802.11 frame and it has no MAC.

Scale the time-domain samples to about 2^14, matching the sine-wave example.

## Steps

1. Load the ADI `fmcomms2/zed` image and confirm `iio_info` lists `ad9361-phy`, `cf-ad9361-lpc`, and `cf-ad9361-dds-core-lpc`.
2. Build 32 OFDM symbols. For each symbol, fill the FFT bins, run `ifft`, and prepend the last 16 samples as the cyclic prefix. Use the same sequence on TX1 and TX2.
3. Configure the radio with the table above. Pass the waveform as `sdr.tx([iq, iq])`.
4. Read back `sample_rate`, both LOs, and both RF bandwidths. Discard the first `sdr.rx()` call, then save the next call.

```python
rx0, rx1 = sdr.rx()
np.save("output/course/adi_2x2/01-wideband-ofdm-rx0.npy", np.asarray(rx0, dtype=np.complex64))
np.save("output/course/adi_2x2/01-wideband-ofdm-rx1.npy", np.asarray(rx1, dtype=np.complex64))
```

5. Plot the first 200 samples of each file as I and Q versus time.
6. Drop the cyclic prefix, FFT each symbol, and plot the QPSK data bins for RX1 and for RX2.

## Data to collect

One row, lab `adi_2x2/01-wideband-ofdm`, image `fmcomms2/zed`. Both `.npy` files are length 4096, `complex64`. Record the read-back sample rate and bandwidth, not only the values you wrote.

## Expected result

Each receiver shows a noisy QPSK cloud on the data bins after the cyclic prefix is removed. The two IQ time plots are the same waveform seen on two chains. A peak at DC or a single tone means the OFDM bins were not filled.

## Compare with

[openwifi/01-wifi4.md](../openwifi/01-wifi4.md). That lab is a real 802.11 MAC on one chain and a 20 MHz channel. This lab is the same chips with both chains, a 30.72 MHz sample clock, and no MAC.

## Report questions

- What sample rate did the chip read back, and how does it sit relative to a 20 MHz Wi-Fi channel?
- After removing the cyclic prefix, which FFT bins carry data, and which bins are the pilots?
- Do RX1 and RX2 land on the same constellation, or does one chain rotate or drop out?
