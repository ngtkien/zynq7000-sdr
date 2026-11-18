# FIR and 56 MHz

ADI image. The analog bandwidth the AD9361 filter is allowed to use stops at 56 MHz. This lab loads a wide FIR and reads that bandwidth back.

## Purpose

Program a custom baseband filter with `libad9361-iio` and record the sample rate and the analog bandwidth the driver reports.

## What you need

- One ZedBoard + FMCOMMS3 on `projects/fmcomms2/zed`.
- Python packages `pyadi-iio` and `ad9361` (the binding built from `repos/analogdevicesinc/libad9361-iio`).
- The filter note saved with the FMCOMMS2 pages, and the function `ad9361_set_bb_rate_custom_filter_manual` in `repos/analogdevicesinc/libad9361-iio/ad9361.h`.

## Signal and radio settings

The call below follows the C header. `rate` is the baseband sample rate. `Fpass` and `Fstop` are the digital passband and stopband edges. `wnom_tx` and `wnom_rx` are the analog filter bandwidths.

| Argument | Value | Role |
|----------|-------|------|
| `rate` | 61440000 | Highest standard sample rate of the chip |
| `Fpass` | 18000000 | Digital passband edge |
| `Fstop` | 22000000 | Digital stopband edge |
| `wnom_tx`, `wnom_rx` | 56000000 | Analog bandwidth the filter is allowed to use |

Both channels stay enabled. TX gain −30 dB. LOs at 2437000000. After the call, transmit the lab 01 QPSK-OFDM waveform only if it still fits in the new sample rate: rebuild it at 61.44 MHz with the same 64-point FFT, or send a short complex tone at 1 MHz so the capture is easy to see. Say which one you sent in the row.

## Steps

1. Open the radio and pass the PHY device into the binding. In pyadi-iio that object is `sdr._ctrl` (`ad9361-phy`).

```python
import adi
import ad9361 as libad9361

sdr = adi.ad9361(uri="ip:analog.local")
libad9361.set_bb_rate_custom_filter_manual(
    sdr._ctrl, 61440000, 18000000, 22000000, 56000000, 56000000
)
print(sdr.sample_rate, sdr.rx_rf_bandwidth, sdr.tx_rf_bandwidth)
```

2. Read `filter_fir_config` through `sdr.filter` and confirm the FIR is enabled.
3. Send the tone or the rebuilt OFDM waveform on both transmitters. Save:

```text
output/course/adi_2x2/05-fir-56mhz-rx0.npy
output/course/adi_2x2/05-fir-56mhz-rx1.npy
```

4. Plot a periodogram of RX1 from  −30.72 MHz to +30.72 MHz and mark the 18 MHz passband edge.

## Data to collect

One row. The sample-rate and RF-bandwidth columns are the printed read-back, including a value the driver clamps. Record the FIR enable flag.

## Expected result

The read-back sample rate is 61440000. The analog bandwidth attributes land on 56000000 when the driver accepts `wnom`. The periodogram shows energy inside the passband you programmed. The chip's analog bandwidth does not go past 56 MHz; this lab is that ceiling.

## Compare with

[01-wideband-ofdm.md](01-wideband-ofdm.md), which runs at 30.72 MHz and a 20 MHz RF bandwidth.

## Report questions

- What did `sample_rate`, `rx_rf_bandwidth`, and `tx_rf_bandwidth` print after the call?
- What analog bandwidth is the filter allowed to use on this chip?
- Did you send the rebuilt OFDM waveform or the 1 MHz tone, and where is that energy on the periodogram?
