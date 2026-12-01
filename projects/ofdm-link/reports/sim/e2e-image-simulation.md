# M-C2 — End-to-end image transfer over simulated OFDM link: PASS

Date: 2026-06-10. Status: **PASS**.

## What was validated

A complete application-layer transfer using only the validated PHY models —
no hardware. This is the bridge milestone between theory (Wave 3) and the
application goals D0 (image transfer) / D1 (video streaming).

## Pipeline

```
testimg.png (558 bytes, real PNG)
  → xfr_image_tx: fragment into 6 frames, custom PSDU format
      magic 'IM' | seq | total | len(2 LE) | payload | CRC16-CCITT
    chunk = 100 bytes, 12 Mbps, frames concatenated with 200-sample gaps
  → CHANNEL (all impairments simultaneously):
      CFO +17 kHz
      multipath echo 400 ns at -8 dB (2-ray, h=[1, ..., 0.4e^-j0.5] @tap 9)
      AWGN 22 dB SNR
  → xfr_image_rx: scan/decode loop
      ofdm_rx per frame → magic check → CRC16 verify → consume exact
      frame length → reassemble in seq order
  → rximg.png
```

## Result

```
image: 558 bytes
tx waveform: 12160 samples, 6 chunks (0.4s gen)
rx done in 27.8s: 6 frames decoded
  frame seq=0..4 len=100 crc_ok=1   (all five)
  frame seq=5   len=58  crc_ok=1    (final partial chunk)
RESULT: PASS — rx 558 bytes, byte-identical=1
sha256 tx == sha256 rx  (29d006ca57932669...)
```

**6/6 frames CRC-correct, image byte-identical** through CFO+multipath+noise
simultaneously — a channel harsher than the bench-link conditions expected
at 20-30 m.

## Bugs found and fixed during this milestone

1. **False-positive decodes on noise** — the scan loop advanced by the
   garbage frame's consumed length, skipping past the real frame. Fixed:
   only advance by consumed length when the frame magic validates; otherwise
   hunt forward in fine 40-sample steps. This same failure mode matters for
   the real MAC implementation later — noise false-positives must not
   consume channel time.

2. Hunt step tuning (200 → 40 samples) — coarse hunting missed frame starts.

## What this proves for D0/D1

- The fragmentation/reassembly format works end-to-end; the same header
  layout can be carried into the real link (as UDP payload or raw frames).
- CRC16 per frame gives the error detection needed for selective retransmit
  or simple best-effort display (video streaming will tolerate loss; image
  transfer needs retransmit or FEC — decision point for D0 design).
- Receiver CPU cost is significant in octave (~5 s/frame at 12 Mbps);
  irrelevant for real-time hardware but shapes how simulation tests should
  be sized.

## Artifacts

- `sim/octave/xfr_image_tx.m`, `sim/octave/xfr_image_rx.m` — application framing layer
- `sim/octave/test_e2e_image.m` — end-to-end test
- `sim/octave/testimg.png` / `sim/octave/rximg.png` — evidence (byte-identical)

## Limitations

- Single direction, no retransmission protocol (out of scope for theory phase)
- 558-byte image is small by design (octave decode cost); the framing scales
  trivially — larger images just mean more frames
- Video streaming (D1) will need a different loss tolerance model —
  documented here as a design note: drop frames with bad CRC and rely on
  keyframes, exactly as real video-over-lossy-link systems do
