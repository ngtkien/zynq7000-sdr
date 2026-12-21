# Host MIMO-OFDM reference

[Operator guide](../../../PLUTOSKY.md) · [Host implementation](ofdm_mimo_host.py) · [Tests](test_ofdm_mimo.py) · [FPGA receiver](../../../fpga-platform/docs/ofdm-phy-slot.md)

## Choose the receive model

| Mode | Signal path | Purpose |
|---|---|---|
| SISO | One TX and one RX | Establish packet and video baselines. |
| 1×2 maximal-ratio combining (MRC) | Two receivers observe the same transmitter. | Combine redundant observations using the channel estimates. |
| 2×2 Alamouti | Two transmitters encode one stream over pairs of OFDM symbols. Both receivers contribute to decoding. | Retain a path to the video data when one branch fades. |

Alamouti carries one coded stream. It does not double the video bitrate. The cable fixture approximates a diagonal channel matrix. A field channel also includes TX1 → RX2 and TX2 → RX1 paths, delays and moving reflectors.

## Trace a packet

1. The [video engine](../ofdm-ota/ofdm_long_range_video.py) splits MPEG-TS into groups of six data and three parity packets. Each data chunk carries up to six 188-byte TS packets. Any six independent valid chunks can recover a group.
2. `build_tx_2x2_alamouti` constructs the training fields, coded symbols and paired waveforms. Preserve sample alignment when packing TX1 I/Q and TX2 I/Q into a single DMA transfer.
3. The [replay detector](../ofdm-ota/replay_video_channel.py) checks the two long training peaks on each branch. Their spacing is 80 samples in this orthogonal preamble, including the 16-sample guard. The ordinary SISO detector expects 64 samples.
4. `decode_2x2_alamouti` uses the first training peak and both sample streams. With `track_phase=True`, pilot estimates correct rotation before combining conjugated symbols. A strong training pair on either branch can trigger replay decoding.
5. Check service bits, packet FCS and exact payloads before counting successes. Count each sequence once in a cyclic capture. Verify the recovered block CRC, stream hash and decoded frame count separately.

## Run a branch-loss experiment

Run from the repository root with the [host prerequisites](../../../PLUTOSKY.md#1-prepare-the-host). The commands use localhost and the sample video.

```sh
(cd projects/ofdm-link/rf-demos/ofdm-mimo && python3 -m unittest test_ofdm_mimo)
for loss in 0-0 60-0 0-60; do
  rx1=${loss%-*}
  rx2=${loss#*-}
  python3 projects/ofdm-link/rf-demos/ofdm-ota/replay_video_channel.py \
    --alamouti --center-mhz 920 --rate 6 --snr-db 9 --seconds 60 \
    --fade-db "$rx1" "$rx2" --out "output/alamouti-$loss.json"
done
```

The two losses are in RX1, RX2 order and apply after setting branch power relative to noise. The simulated carrier sets a 0.3 ppm offset, or 276 Hz at 920 MHz. Changing it does not model frequency-dependent antenna gain or path loss.

Compare `rx_fps_avg`, `max_frame_gap_s`, `rejected`, `fec.blocks_fec_recovered` and `fec.blocks_dropped`. A rejected packet can be repaired. A partial group at shutdown can also explain a difference between transmitted and recovered counts. The M1 SISO scorer is specific to its ten-minute preset.

## Hardware boundary

The [conducted experiment](../../reports/rf-demos/m1-920-dual-path.md#synchronized-22-hardware-test) used cyclic host-generated I/Q and offline decoding. Its capture scripts are local experiment files. The replay command above is the reproducible software path. Neither the field runner nor the FPGA SISO transmitter generates a continuous synchronized Alamouti stream.

For the next hardware run, preserve the two channels in one timed buffer, record overruns and underruns, and measure packet sequence gaps. Compare both branches with each branch alone while holding total transmitted power constant. Keep the measured cable attenuation and digital waveform scaling in the log.
