#!/usr/bin/env python3
"""Build and offline-verify a looping H.265 OLRV packet stream for standalone TX."""
import argparse
import json
import shutil
import struct
import subprocess
import sys
from pathlib import Path

_REPO_ROOT = Path(__file__).resolve().parents[4]
_OFDM_OTA_DIR = _REPO_ROOT / "projects" / "ofdm-link" / "rf-demos" / "ofdm-ota"
if str(_OFDM_OTA_DIR) not in sys.path:
    sys.path.insert(0, str(_OFDM_OTA_DIR))

import ofdm_long_range_video as olrv


def encode_mpegts_clip(
    video_path: Path,
    duration_s: float,
    width: int = 1280,
    height: int = 720,
    fps: float = 15.0,
    bitrate_kbps: int = 275,
) -> bytes:
    """Encode a fixed-duration H.265 low-latency MPEG-TS clip using repo encoder settings."""
    if not shutil.which("ffmpeg"):
        raise RuntimeError("ffmpeg binary not found in PATH")
    gop = max(8, int(round(fps)))
    maxrate = max(bitrate_kbps + 80, int(round(bitrate_kbps * 1.2)))
    bufsize = max(150, int(round(bitrate_kbps * 0.6)))
    cmd = ["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error"]
    if video_path.is_file():
        cmd.extend(["-stream_loop", "-1", "-i", str(video_path)])
    else:
        cmd.extend(["-f", "lavfi", "-i", f"testsrc=size={width}x{height}:rate={fps:.3f}"])
    cmd.extend([
        "-an", "-t", f"{duration_s:.3f}",
        "-vf", f"scale={width}:{height}",
        "-r", f"{fps:.3f}",
        "-pix_fmt", "yuv420p",
        "-b:v", f"{bitrate_kbps}k",
        "-maxrate", f"{maxrate}k",
        "-bufsize", f"{bufsize}k",
        "-g", str(gop),
        "-bf", "0",
        "-c:v", "libx265",
        "-preset", "ultrafast",
        "-tune", "zerolatency",
        "-x265-params", f"aud=1:repeat-headers=1:keyint={gop}:min-keyint={gop}:scenecut=0:log-level=none",
        "-mpegts_flags", "resend_headers",
        "-flush_packets", "1",
        "-f", "mpegts",
        "pipe:1",
    ])
    proc = subprocess.run(cmd, capture_output=True, check=True)
    if not proc.stdout:
        raise RuntimeError(f"ffmpeg produced empty MPEG-TS output: {proc.stderr.decode(errors='replace')}")
    return proc.stdout


def build_olrv_packets(
    ts_bytes: bytes,
    session_id: int = 0x0920,
    k_chunks: int = 6,
    m_parity: int = 3,
) -> tuple[list[bytes], int]:
    """Slice MPEG-TS bytes on 188-byte boundaries into K+M GF(256) OLRV packets."""
    block_cap = k_chunks * olrv.OLRV_CHUNK_BYTES
    usable = len(ts_bytes) - (len(ts_bytes) % olrv.TS_PKT_BYTES)
    if usable == 0:
        raise ValueError("MPEG-TS output contains zero complete 188-byte packets")
    pkts: list[bytes] = []
    bseq = 0
    for off in range(0, usable, block_cap):
        block = ts_bytes[off : min(usable, off + block_cap)]
        if not block:
            break
        pkts.extend(
            olrv.packetize_ts_block(
                block,
                session_id=session_id,
                block_seq=bseq,
                k_chunks=k_chunks,
                m_parity=m_parity,
            )
        )
        bseq += 1
    return pkts, bseq


def verify_two_pass_loop(
    olrv_file: Path,
    expected_blocks: int,
    source_ts: bytes,
) -> dict:
    """Verify both reconstructed passes byte-for-byte and decode through EOF."""
    raw = olrv_file.read_bytes()
    pkt_len = olrv.OLRV_PAYLOAD_BYTES
    n_pkts = len(raw) // pkt_len
    if len(raw) == 0 or len(raw) % pkt_len != 0:
        raise AssertionError(f"Invalid OLRV file size {len(raw)}")

    assembler = olrv.OlrvBlockAssembler(max_pending=8, reorder_s=0.15, expect_start=False)
    received = bytearray()
    for pass_idx in range(2):
        for idx in range(n_pkts):
            pkt = bytearray(raw[idx * pkt_len : (idx + 1) * pkt_len])
            orig_bseq = struct.unpack_from("!I", pkt, 8)[0]
            struct.pack_into("!I", pkt, 8, orig_bseq + pass_idx * expected_blocks)
            ready = assembler.feed(bytes(pkt))
            if ready is not None:
                received.extend(ready[1])
    for _, payload in assembler.drain(final=True, expected=2 * expected_blocks):
        received.extend(payload)
    snap = assembler.get_stage_snapshot()
    if (snap["blocks_ok"] != 2 * expected_blocks or snap["blocks_dropped"]
            or snap["blocks_crc_err"] or received != source_ts * 2):
        raise RuntimeError(f"Two-pass OLRV reconstruction failed: {snap}")

    def count_frames(data):
        output = subprocess.check_output([
            "ffprobe", "-v", "quiet", "-f", "mpegts", "-select_streams", "v:0",
            "-count_frames", "-show_entries", "stream=nb_read_frames", "-of", "json", "pipe:0",
        ], input=data)
        return int(json.loads(output)["streams"][0]["nb_read_frames"])

    expected = 2 * count_frames(source_ts)
    frames = count_frames(received)
    if frames != expected or frames == 0:
        raise RuntimeError(f"Decoded {frames} frames, expected {expected}")
    return {
        "verify_blocks_ok": snap["blocks_ok"],
        "verify_blocks_dropped": snap["blocks_dropped"],
        "verify_blocks_crc_err": snap["blocks_crc_err"],
        "verify_frames_decoded": frames,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Build pre-encoded H.265 OLRV looping clip for standalone TX")
    parser.add_argument("--video", default=olrv.DEFAULT_VIDEO, help="Source MP4 video path")
    parser.add_argument("--output", required=True, help="Output packed OLRV binary path")
    parser.add_argument("--duration", type=float, default=20.0, help="Clip duration in seconds (default 20)")
    parser.add_argument("--width", type=int, default=1280)
    parser.add_argument("--height", type=int, default=720)
    parser.add_argument("--fps", type=float, default=15.0)
    parser.add_argument("--bitrate-kbps", type=int, default=275)
    parser.add_argument("--session-id", type=lambda x: int(x, 0), default=0x0920)
    parser.add_argument("--k-chunks", type=int, default=6)
    parser.add_argument("--m-parity", type=int, default=3)
    parser.add_argument("--verify-loop", action="store_true", help="Decode 2 consecutive passes offline")
    args = parser.parse_args()

    ts_bytes = encode_mpegts_clip(
        Path(args.video),
        duration_s=args.duration,
        width=args.width,
        height=args.height,
        fps=args.fps,
        bitrate_kbps=args.bitrate_kbps,
    )
    pkts, n_blocks = build_olrv_packets(
        ts_bytes,
        session_id=args.session_id,
        k_chunks=args.k_chunks,
        m_parity=args.m_parity,
    )

    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(b"".join(pkts))

    n_pkts = len(pkts)
    recommended_pacing_us = max(14500, int(round((args.duration * 1_000_000.0) / max(n_pkts, 1))))
    summary = {
        "output": str(out_path),
        "video": str(args.video),
        "blocks": n_blocks,
        "packets": n_pkts,
        "file_bytes": out_path.stat().st_size,
        "clip_duration_s": args.duration,
        "recommended_pacing_us": recommended_pacing_us,
    }
    if args.verify_loop:
        summary.update(
            verify_two_pass_loop(
                out_path,
                expected_blocks=n_blocks,
                source_ts=ts_bytes,
            )
        )
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
