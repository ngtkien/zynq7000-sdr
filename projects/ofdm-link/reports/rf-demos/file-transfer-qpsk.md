# M-D0 — GNU Radio QPSK file transfer over two PlutoSky boards

**Date:** 2026-11-27 · **Status:** done · **Workstream:** D/application

## Goal

Demonstrate file transfer over the real two-board RF link using the vendor-firmware GNU Radio path after the openwifi pivot. For this milestone-equivalent, the received file must be byte-identical to the transmitted file.

This is not an 802.11/openwifi transport test. It is the vendor demo QPSK link running on the proven vendor FPGA/firmware.

## What was done

- Both boards were restored to vendor firmware `v0.38` and verified reachable through IIO:
  - board 1 / TX: `ip:192.168.5.200`
  - board 2 / RX: `ip:192.168.5.201`
- Working copies of the vendor `03_Two-PC-File-Transfer` flowgraphs were created under:
  - `projects/ofdm-link/rf-demos/qpsk-file-transfer/TX/`
  - `projects/ofdm-link/rf-demos/qpsk-file-transfer/RX/`
- The flowgraphs were adapted for the one-host/two-board bench:
  - TX URI `ip:192.168.5.200`
  - RX URI `ip:192.168.5.201`
  - center frequency `2.45e9` Hz (ISM band choice instead of the vendor default 2.0 GHz)
  - TX attenuation 10 dB
  - RX manual gain 35 dB
- A 4-second test MP4 was generated with ffmpeg:
  - `sample.mp4`
  - 78,056 bytes
  - sha256 `970ff861f6a893cb2e323e897ecf5bae46bf4e6c60bd334e041d5c486c46e71b`
- RX was started first, then TX. TX initially transmitted debug frames, then automatically switched to file frames after 12 seconds.
- Antennas were used over a short bench distance. TX/RX were stopped immediately after completion to end RF transmission.

## Evidence

Evidence directory: `projects/ofdm-link/results/gnuradio-file-transfer-2026-11-27/`

Important files:

- `sample.mp4` — source file
- `received.mp4` — received file
- `received.mp4.status.jsonl` — receiver frame/CRC status log
- `grtx.log`, `grrx.log` — flowgraph stdout logs
- `SHA256SUMS`

Receiver completion record:

```json
{
  "event": "complete",
  "state": "complete",
  "progress": 100.0,
  "encoded_received": 77906,
  "encoded_total": 77906,
  "unique_frames": 2165,
  "expected_frames": 2165,
  "missing_so_far": 0,
  "not_received_frames": 0,
  "duplicate_frames": 8,
  "invalid_frames": 0,
  "crc_ok": true,
  "crc_attempts": 1,
  "expected_crc32": "ef99cb37",
  "received_crc32": "ef99cb37"
}
```

Hash comparison:

```
970ff861f6a893cb2e323e897ecf5bae46bf4e6c60bd334e041d5c486c46e71b  sample.mp4
970ff861f6a893cb2e323e897ecf5bae46bf4e6c60bd334e041d5c486c46e71b  received.mp4
```

`cmp` result: byte-identical.

`ffprobe` on the received file:

```
format_name=mov,mp4,m4a,3gp,3g2,mj2
duration=4.000000
size=78056
```

## Acceptance gate result

| Gate | Expected | Actual | Pass? |
|---|---|---|---|
| Both boards run vendor firmware | vendor `v0.38`, IIO reachable | both boards report `fw_version: v0.38` and `ad9361-phy` | PASS |
| RF link synchronization | RX recognizes TX debug frames | `training_frames` increased before file transfer | PASS |
| File frame delivery | all expected frames received | 2165/2165 unique frames, 0 missing, 0 invalid | PASS |
| CRC validation | receiver CRC matches header CRC | `ef99cb37 == ef99cb37`, first attempt | PASS |
| Byte-identical output | source/received SHA-256 match | exact match, `cmp` byte-identical | PASS |
| MP4 validity | received file is parseable/playable | ffprobe reads MP4, duration 4.0 s | PASS |

## Deviations / surprises

- The vendor demo uses a proprietary/simple QPSK framing scheme with repetition and CRC. It is not 802.11, does not use openwifi, and does not validate the openwifi datapath.
- GNU Radio companion was not needed; the generated Python flowgraphs ran directly. The host already had the required GNU Radio IIO/FMCOMMS blocks, Qt GUI bindings, libiio, PyQt5, and QtMultimedia.
- Network addresses were configured at runtime only. They will need to be re-entered if a board is power-cycled.
- The SD boot partition on board 2 had a dirty-FAT warning from earlier hard power cycles, but all vendor boot files and the restored `uEnv.txt` were hash-verified against the factory backup before rebooting.

## Next

- Use the same RF link configuration for the live-camera demo (`04_Two-PC-Live-Camera`).
- The camera transmitter generated Python is not present in the vendor demo archive; inspect/generate it before the video milestone.
- A camera device is required on the host for the live-video TX path.
