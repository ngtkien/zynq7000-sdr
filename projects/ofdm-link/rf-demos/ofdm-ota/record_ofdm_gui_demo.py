#!/usr/bin/env python3
"""Record a dual TX (.201) + RX (.200) 720p OFDM PyQt5 GUI demo across all 3 tabs.

Runs offscreen by default (QT_QPA_PLATFORM=offscreen) while driving live RF over
two PlutoSky 7020 boards via a shared OfdmVideoEngine(role='both'), producing:
  - ofdm_ota_tx_rx_record.mp4          (1920x580 @ 12 fps H.264, 13.0s)
  - ofdm_ota_tx_rx_record.webp         (1440x435 @ 12 fps looping WebP < 8 MB)
  - 01_tx_rx_tab1_phy_scopes.png       (1920x580 snapshot at t=3.0s)
  - 02_tx_rx_tab2_rf_controls.png      (1920x580 snapshot at t=7.0s)
  - 03_tx_rx_tab3_fpga_v4_csr.png      (1920x580 snapshot at t=11.5s)
  - ofdm_ota_tx_rx_record_metrics.json (recorded RF, CSR, and media metadata)
"""
import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from types import SimpleNamespace

if '--onscreen' not in sys.argv and '-h' not in sys.argv and '--help' not in sys.argv:
    os.environ.setdefault('QT_QPA_PLATFORM', 'offscreen')

from PIL import Image, ImageDraw, ImageFont

import iio_burst_link as link
import ofdm_live_video as vid
import ofdm_phy_host as phy

_LANCZOS = Image.Resampling.LANCZOS if hasattr(Image, 'Resampling') else Image.LANCZOS
_CANVAS_W = 1920
_CANVAS_H = 580
_HEADER_H = 40
_PANEL_W = 952
_PANEL_H = 536

_TAB_SCHEDULE = (
    (0.0, 5.0, 0, 'PHY & Scopes'),
    (5.0, 9.0, 1, 'RF & Link Controls'),
    (9.0, 99.0, 2, 'FPGA ofdm_phy CSR'),
)


def _load_font(size: int = 15):
    for cand in (
        '/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf',
        '/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf',
        '/usr/share/fonts/TTF/DejaVuSans-Bold.ttf',
        '/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf',
    ):
        if os.path.isfile(cand):
            try:
                return ImageFont.truetype(cand, size)
            except Exception:
                pass
    return ImageFont.load_default()


def _qpixmap_to_pil(pix) -> Image.Image:
    from PyQt5 import QtGui

    qimg = pix.toImage().convertToFormat(QtGui.QImage.Format_RGB888)
    ptr = qimg.constBits()
    ptr.setsize(qimg.byteCount())
    return Image.frombytes(
        'RGB',
        (qimg.width(), qimg.height()),
        bytes(ptr),
        'raw',
        'RGB',
        qimg.bytesPerLine(),
        1,
    )


def _compose_frame(
    tx_pil: Image.Image,
    rx_pil: Image.Image,
    font,
    t_sec: float,
    tab_name: str,
    args,
    stats: dict,
    rx_csr: dict | None,
) -> Image.Image:
    canvas = Image.new('RGB', (_CANVAS_W, _CANVAS_H), (9, 13, 20))
    draw = ImageDraw.Draw(canvas)

    draw.rectangle([0, 0, _CANVAS_W - 1, _HEADER_H - 1], fill=(15, 23, 42))
    draw.line([(0, _HEADER_H - 1), (_CANVAS_W - 1, _HEADER_H - 1)], fill=(30, 41, 59), width=1)

    mod_label = vid._ideal_constellation_pts(args.rate)[0]
    left_hdr = (
        f"TX {args.tx_ip} -> RX {args.rx_ip} | "
        f"{args.freq / 1e9:.3f} GHz | {args.sample_rate // 1_000_000} MSPS | "
        f"{args.rate} Mbps {mod_label}"
    )
    fcs_ok = rx_csr.get('fcs_ok_cnt', 0) if rx_csr else 0
    right_hdr = (
        f"t={t_sec:4.1f}s | Tab: {tab_name} | "
        f"RX {stats['rx_fps_inst']:.1f} fps | EVM {stats['mean_evm_pct']:.1f}% | "
        f"Goodput {stats['goodput_mbps']:.2f} Mbps | HW FCS {fcs_ok}"
    )
    draw.text((12, 11), left_hdr, fill=(226, 232, 240), font=font)
    bbox = draw.textbbox((0, 0), right_hdr, font=font)
    rx_x = max(720, _CANVAS_W - (bbox[2] - bbox[0]) - 12)
    draw.text((rx_x, 11), right_hdr, fill=(56, 189, 248), font=font)

    tx_scaled = tx_pil if tx_pil.size == (_PANEL_W, _PANEL_H) else tx_pil.resize((_PANEL_W, _PANEL_H), _LANCZOS)
    rx_scaled = rx_pil if rx_pil.size == (_PANEL_W, _PANEL_H) else rx_pil.resize((_PANEL_W, _PANEL_H), _LANCZOS)
    canvas.paste(tx_scaled, (6, 42))
    canvas.paste(rx_scaled, (962, 42))
    return canvas


def main():
    ap = argparse.ArgumentParser(description='Record dual TX/RX 720p OFDM GUI demo across all 3 tabs.')
    ap.add_argument('--tx-ip', default=link.DEFAULT_TX_IP)
    ap.add_argument('--rx-ip', default=link.DEFAULT_RX_IP)
    ap.add_argument('--sample-rate', type=int, default=20_000_000, choices=[10_000_000, 20_000_000])
    ap.add_argument('--freq', type=float, default=2.495e9)
    ap.add_argument('--rate', type=int, default=24, choices=phy.ALL_RATES)
    ap.add_argument('--tx-atten', type=float, default=10.0)
    ap.add_argument('--rx-gain', type=float, default=35.0)
    ap.add_argument('--video-file', default=vid.DEFAULT_VIDEO)
    ap.add_argument('--fps', type=float, default=13.5)
    ap.add_argument('--quality', type=int, default=80)
    ap.add_argument('--duration', type=float, default=13.0)
    ap.add_argument('--record-fps', type=float, default=12.0)
    ap.add_argument('--out-dir', default='projects/ofdm-link/results/ofdm-ota')
    ap.add_argument('--onscreen', action='store_true')
    args = ap.parse_args()

    from PyQt5 import QtWidgets

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    mp4_path = out_dir / 'ofdm_ota_tx_rx_record.mp4'
    webp_path = out_dir / 'ofdm_ota_tx_rx_record.webp'
    metrics_path = out_dir / 'ofdm_ota_tx_rx_record_metrics.json'
    snap_paths = {
        36: out_dir / '01_tx_rx_tab1_phy_scopes.png',
        84: out_dir / '02_tx_rx_tab2_rf_controls.png',
        138: out_dir / '03_tx_rx_tab3_fpga_v4_csr.png',
    }

    app = QtWidgets.QApplication(sys.argv)
    font = _load_font(15)

    engine = vid.OfdmVideoEngine(
        role='both',
        tx_ip=args.tx_ip,
        rx_ip=args.rx_ip,
        sample_rate=args.sample_rate,
        freq_hz=args.freq,
        rate_mbps=args.rate,
        tx_atten_db=args.tx_atten,
        rx_gain_db=args.rx_gain,
        gain_mode='manual',
        video_path=args.video_file,
        target_fps=args.fps,
        jpeg_quality=args.quality,
    )

    tx_args = SimpleNamespace(
        role='tx',
        tx_ip=args.tx_ip,
        rx_ip=args.rx_ip,
        sample_rate=args.sample_rate,
        freq=args.freq,
        rate=args.rate,
        tx_atten=args.tx_atten,
        rx_gain=args.rx_gain,
        gain_mode='manual',
        video_file=args.video_file,
        fps=args.fps,
        quality=args.quality,
        fec_ratio=vid.DEFAULT_FEC_RATIO,
        no_autostart=True,
        gui_smoke_seconds=0.0,
    )
    rx_args = SimpleNamespace(**vars(tx_args))
    rx_args.role = 'rx'

    win_tx = None
    win_rx = None
    ff_proc = None
    final_stats = {}
    final_tx_csr = None
    final_rx_csr = None
    webp_frames = []
    png_saved = {}

    try:
        print('[REC] Starting shared OfdmVideoEngine(role=both)...', flush=True)
        engine.start()
        win_tx, _ = vid.create_ofdm_window(tx_args, shared_engine=engine)
        win_rx, _ = vid.create_ofdm_window(rx_args, shared_engine=engine)
        win_tx.resize(1280, 720)
        win_rx.resize(1280, 720)
        win_tx.show()
        win_rx.show()

        print('[REC] Waiting for RF warmup (rx_frames >= 6, eq_pts, TX+RX CSR snapshots)...', flush=True)
        warm_deadline = time.monotonic() + 10.0
        warm_ok = False
        while time.monotonic() < warm_deadline:
            win_tx._poll_ui()
            win_rx._poll_ui()
            app.processEvents()
            st = engine.get_stats(include_dsp=True)
            tx_csr, _ = win_tx.csr_poller.get_snapshot()
            rx_csr, _ = win_rx.csr_poller.get_snapshot()
            if (
                st['rx_frames_ok'] >= 6
                and st['eq_pts'] is not None
                and st['tx_spec_db'] is not None
                and tx_csr is not None
                and rx_csr is not None
            ):
                warm_ok = True
                break
            time.sleep(0.03)
        print(
            f'[REC] Warmup done (ok={warm_ok}): rx_frames={st["rx_frames_ok"]} '
            f'rx_fps={st["rx_fps_inst"]:.1f} tx_csr={tx_csr is not None} rx_csr={rx_csr is not None}',
            flush=True,
        )

        ff_cmd = [
            'ffmpeg', '-y', '-nostdin', '-hide_banner', '-loglevel', 'error',
            '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', f'{_CANVAS_W}x{_CANVAS_H}',
            '-r', f'{args.record_fps:.3f}', '-i', '-',
            '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-crf', '20',
            '-movflags', '+faststart', str(mp4_path),
        ]
        ff_proc = subprocess.Popen(ff_cmd, stdin=subprocess.PIPE)

        total_frames = int(round(args.duration * args.record_fps))
        rec_t0 = time.monotonic()
        active_tab = -1
        for idx in range(total_frames):
            t_sec = idx / float(args.record_fps)
            tab_idx, tab_name = 0, 'PHY & Scopes'
            for t0_s, t1_s, ti, tn in _TAB_SCHEDULE:
                if t0_s <= t_sec < t1_s:
                    tab_idx, tab_name = ti, tn
                    break
            if tab_idx != active_tab:
                active_tab = tab_idx
                win_tx.tabs.setCurrentIndex(tab_idx)
                win_rx.tabs.setCurrentIndex(tab_idx)
                print(f'[REC t={t_sec:4.1f}s] Switched both GUIs to Tab {tab_idx}: {tab_name}', flush=True)

            win_tx._poll_ui()
            win_rx._poll_ui()
            app.processEvents()

            tx_pil = _qpixmap_to_pil(win_tx.grab())
            rx_pil = _qpixmap_to_pil(win_rx.grab())
            st = engine.get_stats(include_dsp=False)
            rx_csr, _ = win_rx.csr_poller.get_snapshot()
            frame_rgb = _compose_frame(tx_pil, rx_pil, font, t_sec, tab_name, args, st, rx_csr)

            ff_proc.stdin.write(frame_rgb.tobytes())
            webp_frames.append(frame_rgb.resize((1440, 435), _LANCZOS))

            if idx in snap_paths:
                sp = snap_paths[idx]
                frame_rgb.save(sp, format='PNG')
                png_saved[sp.name] = str(sp)
                print(f'[REC t={t_sec:4.1f}s] Saved snapshot {sp.name}', flush=True)

            target_next = rec_t0 + (idx + 1) / float(args.record_fps)
            while True:
                rem = target_next - time.monotonic()
                if rem <= 0.0:
                    break
                win_tx._poll_ui()
                win_rx._poll_ui()
                app.processEvents()
                time.sleep(min(0.015, rem))

        ff_proc.stdin.close()
        rc = ff_proc.wait(timeout=15)
        ff_proc = None
        if rc != 0:
            raise RuntimeError(f'ffmpeg failed with rc={rc}')

        print(f'[REC] Writing animated WebP ({len(webp_frames)} frames @ 1440x435)...', flush=True)
        for q_webp in (76, 62, 50):
            webp_frames[0].save(
                webp_path,
                save_all=True,
                append_images=webp_frames[1:],
                loop=0,
                duration=83,
                quality=q_webp,
                method=4,
            )
            if webp_path.stat().st_size < 8 * 1024 * 1024:
                break

        final_stats = engine.get_stats(include_dsp=False)
        final_tx_csr, _ = win_tx.csr_poller.get_snapshot()
        final_rx_csr, _ = win_rx.csr_poller.get_snapshot()

    finally:
        if ff_proc is not None:
            try:
                ff_proc.stdin.close()
            except Exception:
                pass
            try:
                ff_proc.terminate()
                ff_proc.wait(timeout=3)
            except Exception:
                pass
        if win_tx is not None:
            win_tx.close()
        if win_rx is not None:
            win_rx.close()
        app.processEvents()
        engine.stop()
        # Explicitly guarantee both boards return to safe v4.0 defaults
        for ip in (args.tx_ip, args.rx_ip):
            csr = link.BoardCSR(ip)
            try:
                csr.restore_safe_defaults()
                csr.set_loopback(False)
            except Exception:
                pass
            finally:
                csr.close()

    record_summary = {
        'tx_ip': args.tx_ip,
        'rx_ip': args.rx_ip,
        'sample_rate_hz': args.sample_rate,
        'freq_hz': args.freq,
        'rate_mbps': args.rate,
        'duration_s': args.duration,
        'record_fps': args.record_fps,
        'total_frames': len(webp_frames),
        'final_stats': final_stats,
        'tx_csr_last': final_tx_csr,
        'rx_csr_last': final_rx_csr,
        'outputs': {
            'mp4': str(mp4_path),
            'mp4_bytes': mp4_path.stat().st_size if mp4_path.exists() else 0,
            'webp': str(webp_path),
            'webp_bytes': webp_path.stat().st_size if webp_path.exists() else 0,
            'png_snapshots': png_saved,
        },
    }
    metrics_path.write_text(json.dumps(record_summary, indent=2) + '\n')
    print(json.dumps(record_summary, indent=2))


if __name__ == '__main__':
    main()
