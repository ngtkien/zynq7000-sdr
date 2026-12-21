# Shared demo samples

Shared inputs for the GNU Radio demos and [OFDM video replay](../PLUTOSKY.md#3-run-offline-first).

| File | Use |
|---|---|
| `sample.mp4` | 640×360 H.264 source for file transfer and replay. The H.265 bench encoder scales it to 1280×720 at 15 fps. |

The portable file-transfer package defaults to `rf-demos/qpsk-file-transfer/TX/sample.jpg`.
Copy or convert from here if you need an MP4 payload:

```bash
cp projects/samples/sample.mp4 \
  projects/ofdm-link/rf-demos/qpsk-file-transfer/TX/sample.mp4
```
