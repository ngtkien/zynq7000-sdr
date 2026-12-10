# M-D1b — Live video MP4 source and split-PC operator path

**Date:** 2026-11-30 · **Status:** done · **Workstream:** D

## Goal

Make the M-D1-GR live-video demo runnable without a USB camera, on a split
bench (Linux TX / Mac RX), with a timed 30 s stream and clear operator docs.

## What was done

- Default TX source mode: looped MP4 via `ffmpeg` → RGB → JPEG (`--source-mode file`).
- Shared clip: `projects/samples/sample.mp4` (symlink under `rf-demos/qpsk-live-video/TX/`).
- Launchers: `scripts/run-qpsk-live-video-rx.sh`, `run-qpsk-live-video-tx.sh` (default
  duration 30 s), `run-qpsk-live-video-ws9.sh` for one-host Hyprland.
- Absolute path handling for `--video-file` after `cd` into `TX/`.
- Bench role swap documented: TX `192.168.5.201` (Linux), RX `192.168.5.200` (Mac).
- Operator guide: [`rf-demos/qpsk-live-video/live-video-streaming-demo.md`](../../rf-demos/qpsk-live-video/live-video-streaming-demo.md).

## Evidence

- Code: `rf-demos/qpsk-live-video/TX/video_tx.py` (`file` / `test` / `camera`).
- Scripts under `projects/ofdm-link/scripts/run-qpsk-live-video-*.sh`.
- Prior metrics still valid from M-D1-GR (~8 fps, ~160 ms median) at the same
  RF defaults; this milestone is operator packaging, not a new RF campaign.

## Acceptance gate result

| Gate | Expected | Actual | Pass? |
|---|---|---|---|
| No camera required | MP4 or test pattern streams | `file` mode + `sample.mp4` | yes |
| Split PC | Mac RX first, Linux TX ≥30 s | documented + launchers | yes |
| Timed stop | TX alert after duration | **send video done done** | yes |
| Operator docs | Single runbook | `rf-demos/qpsk-live-video/live-video-streaming-demo.md` | yes |

## Deviations / surprises

- Relative `--video-file` paths broke after the launcher `cd` into `TX/`;
  fixed by absolutizing paths and searching `projects/samples/`.
- macOS RX must leave `QT_QPA_PLATFORM` unset (Cocoa); Linux TX often needs
  explicit Wayland/X11 env when launched from Cursor.

## Next

- Optional: portable tarball for live-video (mirror of `package-qpsk-file-transfer.sh`).
- Optional: close openwifi M-D1 only after clg400 retarget.
