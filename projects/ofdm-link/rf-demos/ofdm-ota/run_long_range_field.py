#!/usr/bin/env python3
"""Phase 1 (>1 km) long-range OTA field runner: radio setup, logging, plots, clean stop.

Defaults follow the Phase 1 profile: 2.45 GHz (in-band 2.4 GHz ISM), 5 MSPS
QPSK 1/2 (3.0 Mbps), 1x2 MRC, H.265 720p 350 kbps, Polar CFR ON, OLRV FEC.
TX attenuation and RX gain are planned from the distance/antenna/EIRP inputs
unless passed explicitly. One command runs both boards (--role both), samples
telemetry to JSONL/CSV, generates a PNG plot at the end, and always stops the
daemons and returns both boards to the idle/safe CSR state.

Examples:
  # bench-like 1 km profile, both boards on one host
  ./projects/ofdm-link/scripts/run-long-range-field.sh \
      --site roof-1km --distance-m 1000 --tx-antenna-dbi 14 --rx-antenna-dbi 14 \
      --duration 60

  # split control hosts: same options plus --role tx / --role rx --board-ip ...
  python3 run_long_range_field.py --role rx --board-ip 192.168.5.200 ...
  python3 run_long_range_field.py --role tx --board-ip 192.168.5.201 ...

Assumptions (printed at start and stored in summary.json):
  * P_TX = +15.8 dBm at 0 dB TX attenuation (host nominal reference).
  * Vietnam QCVN 54:2020/BTTTT 2.4 GHz wideband data limits: EIRP <= 23 dBm
    (200 mW), PSD <= 10 dBm/MHz. Non-adaptive devices at >= 10 dBm EIRP also
    need MU = (Pout/200 mW) * DC <= 10%, Tx-sequence <= 10 ms and Tx-gap
    >= 3.5 ms. A continuous stream (DC=100%) therefore defaults to EIRP
    < 10 dBm unless --adaptive-lbt is asserted (adaptive LBT/CCA assumed) or a
    duty-cycled/burst mode is used.
  * EIRP = P_TX - TX atten - TX cable loss + TX antenna gain <= lowest cap.
  * AD9361 full-scale input referred to the RX port is +2.5 dBm - gain; the
    planner keeps at least --adc-backoff-db below full scale (OFDM PAPR ~10 dB).
  * RX gain is capped at --max-rx-gain (55 dB, bench-verified) because raising
    gain at weak SNR raises signal and noise together.
"""
from __future__ import annotations

import argparse
import csv
import json
import math
import signal
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
PROJECT_ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import ofdm_long_range_video as lr  # noqa: E402
import long_range_link_budget as budget  # noqa: E402

DEFAULT_OUT_ROOT = PROJECT_ROOT / 'results' / 'field-runs'

CSV_FIELDS = [
    'timestamp_utc', 't_s', 'site', 'role', 'distance_m',
    'freq_hz', 'sample_rate_hz', 'rate_code', 'effective_phy_mbps', 'mimo_mode',
    'tx_atten_db', 'rx_gain_db', 'rx0_hw_gain', 'rx1_hw_gain', 'cfo_hz', 'sfo_ppm_est',
    'rx_frames_decoded', 'fps_live', 'fps_avg', 'rx_goodput_kbps',
    'fcs_ok_cnt', 'fcs_bad_cnt', 'fcs_ok_delta', 'fcs_bad_delta',
    'per_interval_pct', 'per_cum_pct',
    'fec_blocks_ok', 'fec_blocks_fec_recovered', 'fec_blocks_crc_err', 'fec_blocks_dropped',
    'fec_chunks_recovered', 'fec_blocks_missing', 'tx_send_errors',
    'max_rx_gap_s', 'max_frame_gap_s', 'block_latency_p95_ms', 'block_latency_max_ms',
    'rx0_dbfs', 'rx1_dbfs', 'rx0_rssi', 'rx1_rssi', 'mrc_gain_db',
    'lts_locked', 'lts_score', 'rx0_pwr_avg', 'rx1_pwr_avg', 'rx_clip_cnt',
    'tx_max_queue_ms', 'tx_padded_bytes',
    'tx_blocks', 'tx_packets', 'tx_ts_kbps', 'tx_clip_cnt', 'tx_pwr_dbfs',
    'tx_pkt_done_cnt', 'tx_busy', 'tx_gain_mode', 'rx_gain_mode_actual',
]


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description='Phase 1 >1 km long-range OFDM field test runner (TX + RX + logging + plots)')
    p.add_argument('--m1-bench', action='store_true',
                   help='Fixed 600 s conducted profile at 920 MHz with a 30 dB pad')
    p.add_argument('--m1-alamouti', action='store_true',
                   help='Conducted 2x2 Alamouti preset at 920 MHz (TX1 30 dB pad + TX2 20 dB pad)')
    p.add_argument('--confirm-30db-pad', action='store_true',
                   help='Confirm TX1 is physically connected to RX1 through the bench pad')
    p.add_argument('--role', choices=['both', 'rx', 'tx'], default='both')
    p.add_argument('--tx-ip', '--tx-uri', dest='tx_ip', default=lr.link.DEFAULT_TX_IP)
    p.add_argument('--rx-ip', '--rx-uri', dest='rx_ip', default=lr.link.DEFAULT_RX_IP)
    p.add_argument('--board-ip', '--ip', default='', help='Shorthand board IP for --role rx/tx')
    p.add_argument('--site', default='field', help='Site label stored in logs')
    p.add_argument('--distance-m', type=float, default=1000.0, help='Line-of-sight distance (m)')
    p.add_argument('--tx-antenna-dbi', type=float, default=6.0)
    p.add_argument('--rx-antenna-dbi', type=float, default=6.0)
    p.add_argument('--tx-cable-loss-db', type=float, default=0.5,
                   help='TX-side cable/connector loss at the operating frequency (dB)')
    p.add_argument('--rx-cable-loss-db', type=float, default=0.5,
                   help='RX-side cable/connector loss at the operating frequency (dB)')
    p.add_argument('--eirp-limit-dbm', type=float, default=23.0,
                   help='Regulatory EIRP limit (QCVN 54:2020 2.4 GHz: 23 dBm = 200 mW)')
    p.add_argument('--psd-limit-dbm-per-mhz', type=float, default=10.0,
                   help='QCVN 54 non-FHSS 2.4 GHz PSD limit (10 dBm/MHz)')
    p.add_argument('--mu-limit-pct', type=float, default=10.0,
                   help='QCVN 54 non-adaptive medium-utilization limit (%%, 0 disables)')
    p.add_argument('--tx-duty-pct', type=float, default=100.0,
                   help='TX duty cycle (%%) used for MU planning (100 = continuous stream)')
    p.add_argument('--occupied-bw-mhz', type=float, default=0.0,
                   help='Occupied bandwidth for the PSD cap (0 = auto 16.6 MHz * fs/20 MSPS)')
    p.add_argument('--adaptive-lbt', action='store_true',
                   help='Assume QCVN 54 adaptive LBT/CCA equipment (exempts MU/Tx-sequence limits; EIRP+PSD still apply)')
    p.add_argument('--adc-backoff-db', type=float, default=12.0,
                   help='Target OFDM peak/ADC full-scale backoff when planning RX gain (dB)')
    p.add_argument('--target-fade-margin-db', type=float, default=10.0,
                   help='Expected fade margin target for the planned link (dB)')
    p.add_argument('--max-rx-gain', type=float, default=55.0,
                   help='Cap for auto RX gain (dB); 55 dB is bench-verified')
    p.add_argument('--freq', type=float, default=2.45e9,
                   help='RF center frequency (Hz); default in-band 2.45 GHz')
    p.add_argument('--sample-rate', type=int, default=5_000_000)
    p.add_argument('--rate', type=int, default=12,
                   choices=sorted(lr.phy.RATE_PARAMETERS.keys()),
                   help='IEEE 802.11a L-SIG rate code (12=QPSK 1/2 -> 3.0 Mbps @ 5 MSPS)')
    p.add_argument('--codec', choices=['h264', 'h265', 'hevc'], default='h265')
    p.add_argument('--bitrate-kbps', type=int, default=0,
                   help='Auto (0) selects 275 kbps at 0.75 Mbps and 350 kbps otherwise')
    p.add_argument('--width', type=int, default=1280)
    p.add_argument('--height', type=int, default=720)
    p.add_argument('--fps', type=float, default=15.0)
    p.add_argument('--mimo-mode', choices=['mrc', 'siso', 'alamouti'], default='mrc')
    p.add_argument('--tx-branch', choices=['both', 'tx0', 'tx1'], default='both',
                   help='Active TX branch(es) in alamouti mode (both, tx0, tx1)')
    p.add_argument('--tx-atten', type=float, default=None,
                   help='TX attenuation (dB); default auto from EIRP limit')
    p.add_argument('--rx-gain', type=float, default=None,
                   help='RX hardware gain (dB); default auto from link budget')
    p.add_argument('--gain-mode', choices=['manual', 'slow_attack', 'fast_attack'], default='manual')
    p.add_argument('--no-rx1-whiten', action='store_true')
    p.add_argument('--rx0-fade-db', type=float, default=0.0)
    p.add_argument('--no-polar-cfr', action='store_true')
    p.add_argument('--polar-clip-thresh', type=lambda x: int(x, 0), default=0x00004800)
    p.add_argument('--pwr-floor', type=int, default=16)
    p.add_argument('--video', default=lr.DEFAULT_VIDEO)
    p.add_argument('--k-chunks', type=int, default=6)
    p.add_argument('--m-parity', type=int, default=3)
    p.add_argument('--tx-udp-port', type=int, default=9001)
    p.add_argument('--rx-tcp-port', type=int, default=9901)
    p.add_argument('--record-mp4', action='store_true', help='Save remuxed last-video.mp4 on RX')
    p.add_argument('--no-auto-load', action='store_true')
    p.add_argument('--duration', type=float, default=None,
                   help='Run duration in seconds (default 120, or 600 for M1 presets; 0 = until Ctrl+C)')
    p.add_argument('--log-interval', type=float, default=1.0)
    p.add_argument('--out-dir', default='')
    p.add_argument('--quiet', action='store_true')
    p.add_argument('--plan-only', action='store_true',
                   help='Print planned TX/RX settings and exit without touching hardware')
    p.add_argument('--min-fps', type=float, default=5.0,
                   help='Pass criterion: average decoded video fps (default 5; use 10-12 for gold)')
    p.add_argument('--max-fcs-per-pct', type=float, default=10.0,
                   help='Pass criterion: cumulative FCS error rate (%%)')
    p.add_argument('--max-outage-s', type=float, default=2.0,
                   help='Maximum gap after first forwarded good PSDU or decoded frame')
    p.add_argument('--max-dropped-blocks', type=int, default=0)
    p.add_argument('--min-lts-locked', type=int, default=1,
                   help='Pass criterion: minimum observed lts_locked samples (0 disables)')
    return p


def _apply_m1_common(args, *, site: str, mimo_mode: str):
    if args.role != 'both' or args.board_ip:
        raise SystemExit('The M1 bench preset requires both boards')
    # These are programmed settings, not a free-space link budget.
    args.site = site
    args.distance_m = None
    args.freq, args.sample_rate, args.rate = 920e6, 2_500_000, 6
    args.mimo_mode, args.gain_mode = mimo_mode, 'manual'
    args.codec, args.bitrate_kbps = 'h265', 275
    args.width, args.height, args.fps = 1280, 720, 15
    args.k_chunks, args.m_parity = 6, 3
    args.min_fps, args.max_outage_s, args.max_dropped_blocks = 14, 0.5, 0
    args.rx_gain = 55.0


def m1_plan(args):
    _apply_m1_common(args, site='m1-920-conducted', mimo_mode='siso')
    args.duration = 600
    if args.tx_atten is None:
        args.tx_atten = 70.0
    elif not 70 <= args.tx_atten <= 89.75:
        raise SystemExit('M1 TX attenuation must be between 70 and 89.75 dB')
    return dict(path='conducted', pad_db=30, tx_atten_db=args.tx_atten,
                rx_gain_db=args.rx_gain, mode_label='2.5 MSPS BPSK 1/2')


def m1_alamouti_plan(args):
    _apply_m1_common(args, site='m1-920-alamouti', mimo_mode='alamouti')
    args.no_auto_load = True
    if args.duration is None:
        args.duration = 600.0
    elif args.duration <= 0 or not math.isfinite(args.duration):
        raise SystemExit('M1 Alamouti duration must be > 0')
    if args.tx_atten is not None and abs(args.tx_atten - 70.0) > 1e-6:
        raise SystemExit('M1 Alamouti fixes nominal TX1 attenuation at 70 dB (TX2 at 81 dB)')
    args.tx_atten = 70.0
    atten_pair = {'both': (70.0, 81.0), 'tx0': (70.0, 89.75), 'tx1': (89.75, 81.0)}[args.tx_branch]
    return dict(path='conducted-2x2', pad_db=(30, 20), tx_atten_db=args.tx_atten,
                tx_atten_pair_db=atten_pair, tx_branch=args.tx_branch,
                rx_gain_db=args.rx_gain, mode_label='2.5 MSPS Alamouti BPSK 1/2')


def check_m1_ready(args):
    import m1_bench
    if not args.confirm_30db_pad:
        raise SystemExit('Confirm the physical 30 dB pad with --confirm-30db-pad before M1')
    issues = m1_bench.check_boards(args.tx_ip, args.rx_ip, lr.link._project_known_hosts())
    if issues:
        raise SystemExit('M1 network preflight failed. ' + '. '.join(issues))
    # The boot supervisor would otherwise respawn the clip daemon mid-test.
    tx = lr.link.BoardCSR(args.tx_ip)
    try:
        status = tx._run_ssh(
            'pid=$(cat /var/run/tx920-autostart.pid 2>/dev/null); '
            'if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo active; '
            'else echo idle; fi')
        if status != 'idle':
            raise SystemExit('Check and stop the TX autostart supervisor before M1')
    finally:
        tx.close()


def plan_link(args) -> dict:
    d1 = args.tx_antenna_dbi
    d2 = args.rx_antenna_dbi
    fspl = budget.fspl_db(args.freq / 1e6, max(args.distance_m, 1.0) / 1000.0)
    bw_mhz = (args.occupied_bw_mhz if args.occupied_bw_mhz > 0
              else 16.6 * args.sample_rate / 20_000_000.0)
    psd_eirp_cap = args.psd_limit_dbm_per_mhz + 10.0 * math.log10(max(bw_mhz, 1e-6))
    mu_eirp_cap = None
    if (not args.adaptive_lbt) and args.mu_limit_pct > 0 and args.tx_duty_pct > 0:
        mu_eirp_cap = 10.0 * math.log10(
            200.0 * (args.mu_limit_pct / 100.0) / (args.tx_duty_pct / 100.0))
    seq_eirp_cap = None
    if (not args.adaptive_lbt) and args.tx_duty_pct >= 99.0:
        # Tx-sequence <= 10 ms / Tx-gap >= 3.5 ms applies at declared EIRP >= 10 dBm.
        seq_eirp_cap = 9.9
    caps = [args.eirp_limit_dbm, psd_eirp_cap]
    if mu_eirp_cap is not None:
        caps.append(mu_eirp_cap)
    if seq_eirp_cap is not None:
        caps.append(seq_eirp_cap)
    max_eirp_allowed = min(caps)
    if args.adaptive_lbt:
        regime = (f'QCVN54 adaptive LBT/CCA assumed: EIRP<={args.eirp_limit_dbm:.0f} dBm, '
                  f'PSD<={args.psd_limit_dbm_per_mhz:.0f} dBm/MHz')
    elif seq_eirp_cap is not None:
        regime = ('QCVN54 non-adaptive continuous: EIRP<10 dBm '
                  '(MU<=10% and Tx-sequence<=10 ms/gap>=3.5 ms apply at >=10 dBm)')
    else:
        regime = (f'QCVN54 non-adaptive duty-cycled: MU<={args.mu_limit_pct:.0f}%, '
                  'Tx-sequence<=10 ms, gap>=3.5 ms')
    tx_att_auto = max(0.0, math.ceil(
        budget.P_TX_DBM - args.tx_cable_loss_db + d1 - max_eirp_allowed))
    tx_att = float(args.tx_atten) if args.tx_atten is not None else tx_att_auto
    eirp = budget.P_TX_DBM - tx_att - args.tx_cable_loss_db + d1
    p_rx = (budget.P_TX_DBM - tx_att - args.tx_cable_loss_db + d1
            - fspl + d2 - args.rx_cable_loss_db)
    g_max = 2.5 - args.adc_backoff_db - p_rx
    rx_gain_auto = max(0.0, min(args.max_rx_gain, float(math.floor(g_max))))
    rx_gain = float(args.rx_gain) if args.rx_gain is not None else rx_gain_auto
    measured_modes = {
        (5_000_000, 12): ('5 MSPS QPSK 1/2 (3.0 Mbps)', 96.0),
        (2_500_000, 12): ('2.5 MSPS QPSK 1/2 (1.5 Mbps)', 100.0),
        (2_500_000, 6): ('2.5 MSPS BPSK 1/2 (0.75 Mbps)', 103.0),
    }
    mode = measured_modes.get((int(args.sample_rate), int(args.rate)))
    margin = None
    if mode is not None:
        mrc = budget.MRC_GAIN_DB if getattr(args, 'mimo_mode', 'mrc') == 'mrc' else 0.0
        margin = mode[1] + mrc + d1 + d2 - fspl - tx_att - args.tx_cable_loss_db - args.rx_cable_loss_db
    notes = []
    if eirp > max_eirp_allowed + 1e-6:
        notes.append(f'explicit TX atten gives EIRP {eirp:.1f} dBm > planned regulatory cap '
                     f'{max_eirp_allowed:.1f} dBm ({regime})')
    elif args.tx_atten is None and tx_att_auto > 0:
        notes.append(f'TX atten raised {tx_att_auto:.0f} dB to meet regulatory cap '
                     f'{max_eirp_allowed:.1f} dBm')
    if args.rx_gain is None and g_max < 0:
        notes.append('predicted RX input too strong for target ADC backoff at 0 dB gain; '
                     'increase TX attenuation or distance')
    if args.rx_gain is None and rx_gain_auto >= args.max_rx_gain:
        notes.append(f'RX gain capped at {args.max_rx_gain:.0f} dB (auto wanted {g_max:.1f} dB)')
    if margin is not None and margin < args.target_fade_margin_db:
        notes.append(f'predicted fade margin {margin:.1f} dB < target '
                     f'{args.target_fade_margin_db:.1f} dB ({mode[0]}); consider 14 dBi panels, '
                     'a lower-rate mode, duty-cycled/adaptive operation, or licensed EIRP')
    return {
        'fspl_db': round(fspl, 2),
        'p_tx_dbm': budget.P_TX_DBM,
        'tx_atten_db': round(tx_att, 2),
        'tx_atten_auto_db': tx_att_auto,
        'eirp_dbm': round(eirp, 2),
        'within_cap': math.isfinite(eirp) and eirp <= max_eirp_allowed + 1e-6,
        'eirp_limit_dbm': args.eirp_limit_dbm,
        'psd_limit_dbm_per_mhz': args.psd_limit_dbm_per_mhz,
        'occupied_bw_mhz': round(bw_mhz, 3),
        'psd_eirp_cap_dbm': round(psd_eirp_cap, 2),
        'mu_eirp_cap_dbm': None if mu_eirp_cap is None else round(mu_eirp_cap, 2),
        'tx_sequence_eirp_cap_dbm': seq_eirp_cap,
        'max_eirp_allowed_dbm': round(max_eirp_allowed, 2),
        'regulatory_regime': regime,
        'tx_duty_pct': args.tx_duty_pct,
        'adaptive_lbt': bool(args.adaptive_lbt),
        'rx_antenna_dbi': d2,
        'tx_antenna_dbi': d1,
        'tx_cable_loss_db': args.tx_cable_loss_db,
        'rx_cable_loss_db': args.rx_cable_loss_db,
        'p_rx_predicted_dbm': round(p_rx, 2),
        'rx_gain_db': round(rx_gain, 2),
        'rx_gain_auto_db': rx_gain_auto,
        'rx_gain_max_for_backoff_db': round(g_max, 2),
        'adc_backoff_target_db': args.adc_backoff_db,
        'mode_label': mode[0] if mode else '',
        'predicted_fade_margin_db': None if margin is None else round(margin, 2),
        'notes': notes,
    }


def collect_sample(eng, args, plan, prev_fcs):
    m = eng.snapshot_metrics()
    hw = m.get('hw_live', {}) or {}
    fec = m.get('fec', {}) or {}
    t = float(m.get('duration_s', 0.0))
    fcs_ok = int(hw.get('fcs_ok_cnt', 0) or 0)
    fcs_bad = int(hw.get('fcs_bad_cnt', 0) or 0)
    if prev_fcs is None or fcs_ok < prev_fcs[0] or fcs_bad < prev_fcs[1]:
        dok, dbad = fcs_ok, fcs_bad
    else:
        dok, dbad = fcs_ok - prev_fcs[0], fcs_bad - prev_fcs[1]
    tot_d = dok + dbad
    tot_c = fcs_ok + fcs_bad
    el = max(0.01, t)
    tx_ts_kbps = round((m.get('tx_ts_bytes', 0) * 8.0) / el / 1000.0, 2)
    row = {
        'timestamp_utc': utc_now(),
        't_s': round(t, 2),
        'site': args.site,
        'role': args.role,
        'distance_m': args.distance_m,
        'freq_hz': args.freq,
        'sample_rate_hz': args.sample_rate,
        'rate_code': args.rate,
        'effective_phy_mbps': m.get('link_metrics', {}).get('effective_phy_mbps'),
        'mimo_mode': args.mimo_mode,
        'tx_atten_db': plan['tx_atten_db'],
        'rx_gain_db': plan['rx_gain_db'],
        'rx0_hw_gain': hw.get('rx0_hw_gain'),
        'rx1_hw_gain': hw.get('rx1_hw_gain'),
        'cfo_hz': hw.get('cfo_hz'),
        'sfo_ppm_est': hw.get('sfo_ppm_est'),
        'rx_frames_decoded': m.get('rx_frames_decoded', 0),
        'fps_live': m.get('rx_fps_live', 0.0),
        'fps_avg': m.get('rx_fps_avg', 0.0),
        'rx_goodput_kbps': m.get('rx_goodput_kbps', 0.0),
        'fcs_ok_cnt': fcs_ok,
        'fcs_bad_cnt': fcs_bad,
        'fcs_ok_delta': dok,
        'fcs_bad_delta': dbad,
        'per_interval_pct': round(100.0 * dbad / tot_d, 2) if tot_d else 0.0,
        'per_cum_pct': round(100.0 * fcs_bad / tot_c, 2) if tot_c else 0.0,
        'fec_blocks_ok': fec.get('blocks_ok', 0),
        'fec_blocks_fec_recovered': fec.get('blocks_fec_recovered', 0),
        'fec_blocks_crc_err': fec.get('blocks_crc_err', 0),
        'fec_blocks_dropped': fec.get('blocks_dropped', 0),
        'fec_chunks_recovered': fec.get('fec_chunks_recovered', 0),
        'fec_blocks_missing': fec.get('blocks_missing', 0),
        'tx_send_errors': m.get('tx_send_errors', 0),
        'max_rx_gap_s': m.get('max_rx_gap_s'),
        'max_frame_gap_s': m.get('max_frame_gap_s'),
        'block_latency_p95_ms': m.get('block_latency_p95_ms'),
        'block_latency_max_ms': m.get('block_latency_max_ms'),
        'rx0_dbfs': hw.get('rx0_dbfs'),
        'rx1_dbfs': hw.get('rx1_dbfs'),
        'rx0_rssi': hw.get('rx0_rssi'),
        'rx1_rssi': hw.get('rx1_rssi'),
        'mrc_gain_db': hw.get('mrc_gain_db'),
        'lts_locked': hw.get('lts_locked'),
        'lts_score': hw.get('lts_score'),
        'rx0_pwr_avg': hw.get('rx0_pwr_avg'),
        'rx1_pwr_avg': hw.get('rx1_pwr_avg'),
        'rx_clip_cnt': hw.get('rx_clip_cnt'),
        'tx_max_queue_ms': m.get('tx_max_queue_ms'),
        'tx_padded_bytes': m.get('tx_padded_bytes'),
        'tx_blocks': m.get('tx_blocks', 0),
        'tx_packets': m.get('tx_packets', 0),
        'tx_ts_kbps': tx_ts_kbps,
        'tx_clip_cnt': hw.get('tx_clip_cnt'),
        'tx_pwr_dbfs': hw.get('tx_pwr_dbfs'),
        'tx_pkt_done_cnt': hw.get('tx_pkt_done_cnt'),
        'tx_busy': hw.get('tx_busy'),
        'tx_gain_mode': args.gain_mode,
        'rx_gain_mode_actual': args.gain_mode,
    }
    return row, (fcs_ok, fcs_bad), m


def evaluate(metrics, samples, args, plan):
    reasons = list(metrics.get('cleanup_errors', []))
    tx_status_raw = None
    if args.role in ('tx', 'both'):
        tx = metrics.get('hw_tx_daemon') or {}
        tx_status_raw = tx.get('tx_status_raw')
        if tx.get('tx_phy_en_on_exit') is not False or tx.get('tx_busy') is not False:
            reasons.append('TX shutdown unconfirmed')
        if metrics.get('tx_send_errors') or tx.get('tx_errors') or tx.get('udp_rx_dropped'):
            reasons.append('TX packet errors or drops')
        if not metrics.get('tx_packets') or not tx.get('packets_tx'):
            reasons.append('no confirmed TX packets')
        if args.mimo_mode == 'alamouti':
            try:
                tx_st_val = int(str(tx_status_raw), 0) if tx_status_raw is not None else -1
            except ValueError:
                tx_st_val = -1
            if tx_st_val < 0 or (tx_st_val & 0xC):
                reasons.append(f'dual TX underrun or rejected write ({tx_status_raw})')
    if args.role == 'tx':
        return {'verdict': 'FAIL' if reasons else 'TX_ONLY', 'reasons': reasons, 'metrics': {}}
    hw = metrics.get('hw_live', {}) or {}
    fec = metrics.get('fec', {}) or {}
    frames = int(metrics.get('rx_frames_decoded', 0) or 0)
    fps_avg = float(metrics.get('rx_fps_avg', 0.0) or 0.0)
    fps_live = float(metrics.get('rx_fps_live', 0.0) or 0.0)
    fcs_ok = int(hw.get('fcs_ok_cnt', 0) or 0)
    fcs_bad = int(hw.get('fcs_bad_cnt', 0) or 0)
    total = fcs_ok + fcs_bad
    per = 100.0 * fcs_bad / total if total else None
    dropped = int(fec.get('blocks_dropped', 0) or 0)
    recovered = int(fec.get('blocks_fec_recovered', 0) or 0)
    mrc = float(hw.get('mrc_gain_db', 0.0) or 0.0)
    cfo = hw.get('cfo_hz')
    sfo = hw.get('sfo_ppm_est')
    lts_locked_samples = sum(1 for s in samples if s.get('lts_locked'))
    if not metrics.get('hw_rx_daemon'):
        reasons.append('RX shutdown unconfirmed')
    if (args.m1_bench or (args.m1_alamouti and args.duration >= 600)) and not metrics.get('duration_s', 0) >= 600:
        reasons.append('M1 ended before ten minutes')
    run_error = bool(reasons)
    for key in ('max_rx_gap_s', 'max_frame_gap_s'):
        gap = metrics.get(key)
        if gap is None:
            reasons.append(f'missing {key}')
        elif (args.m1_bench or args.m1_alamouti) and key == 'max_frame_gap_s' and gap >= args.max_outage_s:
            reasons.append('M1 frame gap reached 500 ms')
        elif gap > args.max_outage_s:
            reasons.append(f'{key} {gap:.3f} > {args.max_outage_s:.3f}')
    if fec.get('blocks_crc_err'):
        reasons.append('unrecovered block CRC errors')
    if args.role == 'both':
        complete = metrics.get('tx_complete_blocks', 0)
        accounted = fec.get('blocks_ok', 0) + dropped + fec.get('blocks_crc_err', 0)
        if accounted < complete:
            reasons.append(f'{complete - accounted} complete TX blocks unaccounted for')
    if frames <= 0:
        reasons.append('no decoded video frames')
    if fcs_ok <= 0:
        reasons.append('no FCS-OK frames')
    if fps_avg < args.min_fps:
        reasons.append(f'avg fps {fps_avg:.2f} < {args.min_fps:.2f}')
    if dropped > args.max_dropped_blocks:
        reasons.append(f'FEC blocks dropped {dropped} > {args.max_dropped_blocks}')
    if per is not None and per > args.max_fcs_per_pct:
        reasons.append(f'FCS PER {per:.2f}% > {args.max_fcs_per_pct:.2f}%')
    if args.min_lts_locked and lts_locked_samples < args.min_lts_locked:
        reasons.append(f'lts_locked samples {lts_locked_samples} < {args.min_lts_locked}')
    if run_error or not frames:
        verdict = 'FAIL'
    else:
        verdict = 'MARGINAL' if reasons else 'PASS'
    return {
        'verdict': verdict,
        'reasons': reasons,
        'metrics': {
            'frames': frames, 'fps_avg': round(fps_avg, 2), 'fps_live': round(fps_live, 2),
            'fcs_ok': fcs_ok, 'fcs_bad': fcs_bad, 'fcs_per_pct': per,
            'blocks_ok': fec.get('blocks_ok', 0), 'blocks_fec_recovered': recovered,
            'blocks_dropped': dropped, 'blocks_missing': fec.get('blocks_missing', 0),
            'blocks_crc_err': fec.get('blocks_crc_err', 0),
            'max_rx_gap_s': metrics.get('max_rx_gap_s'),
            'max_frame_gap_s': metrics.get('max_frame_gap_s'),
            'mrc_gain_db': mrc, 'cfo_hz': cfo,
            'sfo_ppm_est': sfo, 'lts_locked_samples': lts_locked_samples,
            'tx_status_raw': tx_status_raw,
        },
    }


def make_plot(samples, out_png: Path, role: str):
    if not samples:
        return False
    try:
        import matplotlib
        matplotlib.use('Agg')
        import matplotlib.pyplot as plt
    except Exception as exc:
        print(f'plot skipped (matplotlib unavailable: {exc})', file=sys.stderr)
        return False

    def arr(key):
        return np.array([s.get(key) if s.get(key) is not None else np.nan for s in samples], dtype=float)

    t = arr('t_s')
    fig, axes = plt.subplots(2, 3, figsize=(15, 8), dpi=140)
    ax = axes[0][0]
    if role in ('both', 'rx'):
        ax.plot(t, arr('fps_live'), label='fps live', lw=1.6)
        ax.plot(t, arr('fps_avg'), label='fps avg', lw=1.6)
        ax2 = ax.twinx()
        ax2.plot(t, arr('rx_goodput_kbps'), color='#2ca02c', ls='--', label='goodput kbps')
        ax2.set_ylabel('MPEG-TS goodput (kbps)', color='#2ca02c')
        ax.set_ylabel('Decoded fps')
        ax.legend(loc='upper left', fontsize=8)
        ax.set_title('Video decode / goodput')
    else:
        ax.plot(t, arr('tx_blocks'), label='TX blocks', lw=1.6)
        ax.set_ylabel('TX blocks')
        ax.set_title('TX progress')
        ax.legend(loc='upper left', fontsize=8)
    ax.grid(alpha=0.3)

    ax = axes[0][1]
    if role in ('both', 'rx'):
        ax.plot(t, arr('per_interval_pct'), label='FCS PER interval', lw=1.4)
        ax.plot(t, arr('per_cum_pct'), label='FCS PER cumulative', lw=1.6)
        ax.set_ylabel('FCS error rate (%)')
        ax.set_title('RX FCS errors')
        ax.set_ylim(bottom=0, top=max(5.0, float(np.nanmax(arr('per_cum_pct'))) * 1.15 if np.isfinite(arr('per_cum_pct')).any() else 5.0))
        ax.legend(loc='upper left', fontsize=8)
    else:
        ax.plot(t, arr('tx_pkt_done_cnt'), label='TX pkt done', lw=1.6)
        ax.set_ylabel('TX packet count')
        ax.set_title('TX packets done')
        ax.legend(loc='upper left', fontsize=8)
    ax.grid(alpha=0.3)

    ax = axes[0][2]
    if role in ('both', 'rx'):
        ax.plot(t, arr('fec_blocks_ok'), label='blocks ok', lw=1.6)
        ax.plot(t, arr('fec_blocks_fec_recovered'), label='FEC recovered', lw=1.6)
        ax.plot(t, arr('fec_blocks_dropped'), label='blocks dropped', lw=1.6)
        ax.set_ylabel('OLRV blocks')
        ax.set_title('FEC blocks')
        ax.legend(loc='upper left', fontsize=8)
    else:
        ax.plot(t, arr('tx_clip_cnt'), label='TX clips', lw=1.6)
        ax.set_ylabel('TX clip count')
        ax.set_title('TX CFR clips')
        ax.legend(loc='upper left', fontsize=8)
    ax.grid(alpha=0.3)

    ax = axes[1][0]
    if role in ('both', 'rx'):
        ax.plot(t, arr('rx0_dbfs'), label='RX0 dBFS', lw=1.5)
        ax.plot(t, arr('rx1_dbfs'), label='RX1 dBFS', lw=1.5)
        ax.set_ylabel('RX power (dBFS)')
        ax.set_title('RX input power (DFE power meter)')
        ax.legend(loc='upper left', fontsize=8)
    else:
        ax.plot(t, arr('tx_pwr_dbfs'), label='TX dBFS', lw=1.5)
        ax.set_ylabel('TX power (dBFS)')
        ax.set_title('TX power telemetry')
        ax.legend(loc='upper left', fontsize=8)
    ax.grid(alpha=0.3)

    ax = axes[1][1]
    if role in ('both', 'rx'):
        ax.plot(t, arr('mrc_gain_db'), color='#9467bd', label='MRC gain dB', lw=1.6)
        ax.set_ylabel('MRC gain (dB)')
        ax.set_title('1x2 MRC gain')
        ax.legend(loc='upper left', fontsize=8)
    else:
        ax.plot(t, arr('tx_ts_kbps'), color='#2ca02c', label='TX TS kbps', lw=1.6)
        ax.set_ylabel('TX MPEG-TS kbps')
        ax.set_title('TX video stream')
        ax.legend(loc='upper left', fontsize=8)
    ax.grid(alpha=0.3)

    ax = axes[1][2]
    if role in ('both', 'rx'):
        ax.plot(t, arr('cfo_hz'), label='CFO Hz', lw=1.5)
        ax.set_ylabel('CFO (Hz)')
        ax.set_title('CFO / SFO tracking')
        ax2 = ax.twinx()
        ax2.plot(t, arr('sfo_ppm_est'), color='#ff7f0e', ls='--', label='SFO ppm')
        ax2.set_ylabel('SFO estimate (ppm)', color='#ff7f0e')
        ax.legend(loc='upper left', fontsize=8)
    else:
        ax.plot(t, arr('tx_busy'), label='TX busy', lw=1.5)
        ax.set_ylabel('TX busy')
        ax.set_title('TX state')
        ax.legend(loc='upper left', fontsize=8)
    ax.grid(alpha=0.3)
    for row in axes:
        for a in row:
            a.set_xlabel('Elapsed (s)')
    fig.suptitle(f'Long-range field run ({role})')
    fig.tight_layout()
    out_png.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out_png)
    plt.close(fig)
    return True


def main(argv=None):
    args = build_parser().parse_args(argv)
    if args.board_ip:
        if args.role == 'rx':
            args.rx_ip = args.board_ip
        elif args.role == 'tx':
            args.tx_ip = args.board_ip
        else:
            raise SystemExit('error: use --tx-ip and --rx-ip when --role=both')
    if args.m1_bench and args.m1_alamouti:
        raise SystemExit('Specify at most one of --m1-bench and --m1-alamouti')
    if args.bitrate_kbps == 0:
        args.bitrate_kbps = lr.auto_bitrate_kbps(args.rate, args.sample_rate, 350)
    if args.bitrate_kbps < 0 or args.max_outage_s <= 0 or not math.isfinite(args.max_outage_s):
        raise SystemExit('Invalid bitrate or outage threshold')
    if not args.m1_bench and not args.m1_alamouti and args.duration is None:
        args.duration = 120.0
    if args.m1_bench:
        plan = m1_plan(args)
    elif args.m1_alamouti:
        plan = m1_alamouti_plan(args)
    else:
        plan = plan_link(args)
    if args.m1_bench and (args.plan_only or not args.quiet):
        print('[M1] TX1 through 30 dB pad to RX1, 920 MHz, 2.5 MSPS BPSK 1/2, SISO, '
              f'TX attenuation {args.tx_atten:g} dB, RX gain 55 dB, H.265 720p15 at 275 kbps for 600 s')
    if args.m1_alamouti and (args.plan_only or not args.quiet):
        print('[M1-ALAMOUTI] TX1 (30 dB pad)->RX1 and TX2 (20 dB pad)->RX2, 920 MHz, 2.5 MSPS Alamouti BPSK 1/2, '
              f'branch={args.tx_branch} atten={plan["tx_atten_pair_db"]} dB, RX gain 55 dB, '
              f'H.265 720p15 at 275 kbps for {args.duration:g} s')
    if (args.m1_bench or args.m1_alamouti) and args.plan_only:
        return 0
    if args.plan_only:
        print(f'[plan] site={args.site} role={args.role} distance={args.distance_m:.0f} m '
              f'freq={args.freq/1e6:.3f} MHz fs={args.sample_rate/1e6:.2f} MSPS '
              f'rate={args.rate} mimo={args.mimo_mode}')
        print(f'[plan] video target={args.bitrate_kbps} kbps')
        print(f'[plan] FSPL={plan["fspl_db"]:.2f} dB, P_tx=+{plan["p_tx_dbm"]:.1f} dBm, '
              f'TX atten={plan["tx_atten_db"]:.1f} dB, EIRP={plan["eirp_dbm"]:+.1f} dBm '
              f'(allowed cap {plan["max_eirp_allowed_dbm"]:.1f}), '
              f'P_rx={plan["p_rx_predicted_dbm"]:.2f} dBm, '
              f'RX gain={plan["rx_gain_db"]:.1f} dB'
              + (f', predicted fade margin={plan["predicted_fade_margin_db"]:.1f} dB'
                 if plan.get('predicted_fade_margin_db') is not None else ''))
        print(f'[plan] regulatory: {plan["regulatory_regime"]} '
              f'(PSD cap {plan["psd_eirp_cap_dbm"]:.1f} dBm, BW {plan["occupied_bw_mhz"]:.2f} MHz)')
        for note in plan['notes']:
            print(f'[plan] note: {note}')
        return 0

    if args.role != 'rx':
        if not (args.m1_bench or args.m1_alamouti) and not plan['within_cap']:
            raise SystemExit('TX exceeds the planned EIRP cap. Check the plan with --plan-only.')
        if not Path(args.video).is_file():
            raise SystemExit('Missing video input. Specify a readable file with --video.')
    if args.m1_bench or args.m1_alamouti:
        check_m1_ready(args)
    stamp = datetime.now(timezone.utc).strftime('%Y%m%d-%H%M%SZ')
    outdir = Path(args.out_dir) if args.out_dir else (DEFAULT_OUT_ROOT / f'{stamp}-{args.site}')
    outdir.mkdir(parents=True, exist_ok=True)
    jsonl_path = outdir / 'telemetry.jsonl'
    csv_path = outdir / 'telemetry.csv'
    summary_path = outdir / 'summary.json'
    plot_path = outdir / 'field-plot.png'
    frame_path = outdir / 'last-frame.png'

    if not args.quiet and not (args.m1_bench or args.m1_alamouti):
        print(f'[field] site={args.site} role={args.role} distance={args.distance_m:.0f} m '
              f'freq={args.freq/1e6:.3f} MHz fs={args.sample_rate/1e6:.2f} MSPS '
              f'rate={args.rate} mimo={args.mimo_mode}')
        print(f'[field] plan: FSPL={plan["fspl_db"]:.1f} dB, P_tx=+{plan["p_tx_dbm"]:.1f} dBm, '
              f'TX atten={plan["tx_atten_db"]:.1f} dB, EIRP={plan["eirp_dbm"]:+.1f} dBm '
              f'(allowed cap {plan["max_eirp_allowed_dbm"]:.1f}), '
              f'P_rx={plan["p_rx_predicted_dbm"]:.1f} dBm, '
              f'RX gain={plan["rx_gain_db"]:.1f} dB'
              + (f', predicted fade margin={plan["predicted_fade_margin_db"]:.1f} dB'
                 if plan.get('predicted_fade_margin_db') is not None else ''))
        print(f'[field] regulatory: {plan["regulatory_regime"]}')
        for note in plan['notes']:
            print(f'[field] note: {note}')

    eng = lr.LongRangeVideoEngine(
        role=args.role,
        tx_ip=args.tx_ip,
        rx_ip=args.rx_ip,
        codec=args.codec,
        sample_rate=args.sample_rate,
        freq_hz=args.freq,
        rate_mbps=args.rate,
        tx_atten_db=plan['tx_atten_db'],
        rx_gain_db=plan['rx_gain_db'],
        gain_mode=args.gain_mode,
        mimo_mode=args.mimo_mode,
        polar_cfr=not args.no_polar_cfr,
        polar_clip_thresh=args.polar_clip_thresh,
        pwr_floor=args.pwr_floor,
        video_path=args.video,
        width=args.width,
        height=args.height,
        fps=args.fps,
        bitrate_kbps=args.bitrate_kbps,
        k_chunks=args.k_chunks,
        m_parity=args.m_parity,
        tx_udp_port=args.tx_udp_port,
        rx_tcp_port=args.rx_tcp_port,
        hw_setup=True,
        auto_load_bitstream=not args.no_auto_load,
        rx1_whiten=not args.no_rx1_whiten,
        rx0_fade_db=args.rx0_fade_db,
        out_mp4=str(outdir / 'last-video.mp4') if args.record_mp4 else '',
        tx_preview=False,
        capture_iq=False,
        tx_branch=args.tx_branch,
    )

    def on_signal(_sig, _frame):
        eng.stop_ev.set()

    prev = {}
    for sig in (signal.SIGINT, signal.SIGTERM):
        prev[sig] = signal.signal(sig, on_signal)
    if hasattr(signal, 'SIGHUP'):
        prev[signal.SIGHUP] = signal.signal(signal.SIGHUP, on_signal)

    samples = []
    prev_fcs = None
    final_metrics = {}
    errors = []
    run_started = utc_now()
    started = False
    jfh = jsonl_path.open('w')
    cfh = csv_path.open('w', newline='')
    writer = csv.DictWriter(cfh, fieldnames=CSV_FIELDS, extrasaction='ignore')
    writer.writeheader()

    def write_sample(row):
        samples.append(row)
        jfh.write(json.dumps(row) + '\n')
        jfh.flush()
        writer.writerow(row)
        cfh.flush()

    try:
        eng.start()
        started = True
        if not args.quiet:
            print(lr._startup_banner(eng))
        t0 = time.monotonic()
        next_log = t0
        while not eng.stop_ev.is_set():
            now = time.monotonic()
            elapsed = now - t0
            if args.duration > 0 and elapsed >= args.duration:
                break
            if now >= next_log:
                row, prev_fcs, _ = collect_sample(eng, args, plan, prev_fcs)
                write_sample(row)
                if not args.quiet:
                    print(f'[field {row["t_s"]:6.1f}s] frames={row["rx_frames_decoded"]} '
                          f'fps={row["fps_live"]:.1f} PER={row["per_interval_pct"]:.2f}% '
                          f'fec_rec={row["fec_blocks_fec_recovered"]} drop={row["fec_blocks_dropped"]} '
                          f'mrc={row["mrc_gain_db"]} cfo={row["cfo_hz"]}Hz '
                          f'sfo={row["sfo_ppm_est"]}ppm', flush=True)
                next_log = now + max(0.2, args.log_interval)
            time.sleep(0.05)
    except KeyboardInterrupt:
        pass
    finally:
        try:
            eng.stop()
        except Exception as exc:
            errors.append('engine stop failed')
            print(f'[field] stop error: {exc}', file=sys.stderr)
        if not started and eng.hw is not None:
            for csr, daemon in ((eng.hw.tx_csr, 'pluto_ofdm_tx_daemon'),
                                (eng.hw.rx_csr, 'pluto_ofdm_rx_daemon')):
                if csr is None:
                    continue
                try:
                    csr._run_ssh(f'killall -9 {daemon} 2>/dev/null || true; '
                                 'rm -f /tmp/pluto_lr_tx.json /tmp/pluto_lr_tx.err /tmp/pluto_lr_tx.pid '
                                 '/tmp/pluto_lr_rx.json /tmp/pluto_lr_rx.err /tmp/pluto_lr_rx.pid')
                except Exception:
                    pass
        if started:
            try:
                final_metrics = eng.snapshot_metrics()
                row, prev_fcs, _ = collect_sample(eng, args, plan, prev_fcs)
                write_sample(row)
                if args.role in ('both', 'rx') and eng.decoder.frames_decoded > 0:
                    eng.decoder.save_last_png(str(frame_path))
            except Exception as exc:
                errors.append('final telemetry failed')
                print(f'[field] final telemetry error: {exc}', file=sys.stderr)
        jfh.close()
        cfh.close()
        for sig, handler in prev.items():
            signal.signal(sig, handler)

    verdict = evaluate(final_metrics, samples, args, plan)
    if errors:
        verdict['reasons'].extend(errors)
        verdict['verdict'] = 'FAIL'
    plot_written = make_plot(samples, plot_path, args.role)
    summary = {
        'run_started_utc': run_started,
        'run_ended_utc': utc_now(),
        'site': args.site,
        'role': args.role,
        'distance_m': args.distance_m,
        'frequency_hz': args.freq,
        'sample_rate_hz': args.sample_rate,
        'rate_code': args.rate,
        'mimo_mode': args.mimo_mode,
        'codec': args.codec,
        'bitrate_kbps': args.bitrate_kbps,
        'tx_ip': args.tx_ip,
        'rx_ip': args.rx_ip,
        'link_plan': plan,
        'verdict': verdict,
        'samples': len(samples),
        'plot': str(plot_path) if plot_written else '',
        'last_frame_png': str(frame_path) if frame_path.is_file() else '',
        'telemetry_jsonl': str(jsonl_path),
        'telemetry_csv': str(csv_path),
        'final_metrics': final_metrics,
        'args': {k: v for k, v in vars(args).items() if k != 'video'},
    }
    summary_path.write_text(json.dumps(summary, indent=2) + '\n')
    if not args.quiet:
        vm = verdict.get('metrics', {})
        print(f'[field] verdict={verdict["verdict"]} reasons={verdict["reasons"]}')
        if vm:
            print(f'[field] frames={vm.get("frames")} fps_avg={vm.get("fps_avg")} '
                  f'FCS ok/bad={vm.get("fcs_ok")}/{vm.get("fcs_bad")} '
                  f'PER={vm.get("fcs_per_pct")}% mrc={vm.get("mrc_gain_db")}dB '
                  f'cfo={vm.get("cfo_hz")}Hz sfo={vm.get("sfo_ppm_est")}ppm')
        print(f'[field] logs: {outdir} (summary.json, telemetry.csv/jsonl'
              f'{", field-plot.png" if plot_written else ""})')
    return 0 if verdict['verdict'] in ('PASS', 'TX_ONLY') else 1


if __name__ == '__main__':
    raise SystemExit(main())
