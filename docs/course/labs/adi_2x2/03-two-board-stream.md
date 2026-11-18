# Two-board music and video

Two ZedBoard + FMCOMMS3 pairs, both on the ADI image. The payload is a file, modulated as OFDM IQ. There is no IP stack and no `sdr0`.

## Purpose

Move a short music clip, then a short video clip, from one board to the other on both transmit chains, and write the file back from the receiver.

## What you need

- Two ZedBoard + FMCOMMS3 boards. Each loads `projects/fmcomms2/zed`.
- A host for the sender and a host for the receiver, both with `pyadi-iio` and NumPy.
- One music file and one short video file. Keep each file under 200 kB so one transmit buffer can hold the burst plus a preamble.
- A cable between the boards, or a short bench antenna path at 2.437 GHz. The sync note for two AD9361 devices is `docs/wiki/analog/2x2/wiki.analog.com/resources/eval/user-guides/ad-fmcomms5-ebz/multi-chip-sync.html`. This lab aligns on a preamble in the IQ. It does not share a reference clock.

## Signal and radio settings

Same radio table as [01-wideband-ofdm.md](01-wideband-ofdm.md), on both boards, with these changes:

| Setting | Value |
|---------|-------|
| `tx_cyclic_buffer` | `False` |
| Payload | File bytes, one bit pair per QPSK data bin |
| Preamble | 4 symbols of a known QPSK sequence, identical on both TX chains, before the file |
| Both TX chains | The same burst. The receiver demodulates both RX chains and keeps the chain with the tighter constellation |
| Clip | Mono 16-bit audio at 48 kHz, or a short low-rate video, under 200 kB |

At 30.72 MHz and an 80-sample symbol, 48 data bins × 2 bits is 96 bits per symbol, about 36.9 Mbit/s of raw QPSK bins. A 200 kB file is a small fraction of a second of that rate. A larger file will not fit the single buffer this lab uses.

## Steps

1. On the sender, read the music file as bytes. Map bits onto the QPSK data bins, build the preamble plus the payload, and transmit once with `sdr.tx([burst, burst])`.
2. On the receiver, set `rx_buffer_size` to at least the burst length in samples plus 4096 samples of slack. Call `sdr.rx()` until the preamble shows up, and save both chains.
3. Correlate each chain against the known preamble, drop the cyclic prefixes, FFT, slice the QPSK bins, and pack the bytes. Write `music-out` from the chain you kept.
4. Repeat the same steps with the video file. Save a second pair of IQ files.
5. Play the music file and open the video file. If the bytes do not match, record the byte error count and still keep the IQ.

```text
output/course/adi_2x2/03-two-board-stream-music-rx0.npy
output/course/adi_2x2/03-two-board-stream-music-rx1.npy
output/course/adi_2x2/03-two-board-stream-video-rx0.npy
output/course/adi_2x2/03-two-board-stream-video-rx1.npy
```

## Data to collect

Two rows, one for the music burst and one for the video burst. Name the source file, the recovered file, and the duration. Record which receiver chain you decoded.

## Expected result

The recovered music plays, and the recovered video opens, when the preamble correlation peak is obvious and the constellation is four clusters. A file that is longer than 200 kB is outside this lab; shorten it and run again.

## Compare with

[01-wideband-ofdm.md](01-wideband-ofdm.md) uses the same waveform shape and a cyclic buffer. This lab sends a finite file on two boards.

## Report questions

- How many OFDM symbols did the music file become, and how many samples was the burst?
- Which receiver chain did you keep, and what was the byte error count?
- Why does this lab limit the clip to 200 kB?
