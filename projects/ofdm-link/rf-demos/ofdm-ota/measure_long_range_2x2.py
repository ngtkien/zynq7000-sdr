#!/usr/bin/env python3
"""Conducted 920 MHz 2x2 Alamouti vs 1x1 SISO long-range proof & 10/15 km power analyzer.

Measures real H.265 720p15 (275 kbps, GF(256) K=6 M=3) video streaming across
equivalent path loss, branch imbalance, LO frequency offset, and RX AGC range on
two PlutoSky 7020 boards (.201 TX -> .200 RX), and generates 10 km / 15 km
power-budget tables and plots.
"""
from __future__ import annotations

import argparse
import csv
import json
import math
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

import numpy as np
from PIL import Image

OTA_DIR = Path(__file__).resolve().parent
if str(OTA_DIR) not in sys.path:
    sys.path.insert(0, str(OTA_DIR))

import iio_burst_link as link
import long_range_link_budget as budget
import ofdm_long_range_video as lr

DEFAULT_OUT_DIR = (
    OTA_DIR.parents[1] / 'results' / 'long-range-2x2-proof-2026-12-17'
)
DEFAULT_ASSETS_DIR = (
    OTA_DIR.parents[1] / 'reports' / 'rf-demos' / 'assets' / 'long-range-10km-15km'
)

# Calibrated 920 MHz conducted cable + pad losses on the bench:
#   Path 1 (TX1 -> RX1): 30 dB pad + coax = 30.0 dB
#   Path 2 (TX2 -> RX2): 20 dB pad + coax = 19.0 dB (11.0 dB stronger than Path 1)
PATH1_FIXED_LOSS_DB = 30.0
PATH2_FIXED_LOSS_DB = 19.0
TX1_MIN_ATTEN_DB = 55.0
TX2_MIN_ATTEN_DB = 66.0
MAX_HW_ATTEN_DB = 89.75
MIN_DIGITAL_Q10 = 16  # avoid collapsing below 4 bits of waveform resolution

REG_TX_LEN = 0x94
REG_TX_STATUS = 0x98
REG_TX_TRIMS = 0xA0
REG_TX_CFR = 0xA4


def split_branch_loss(
    equiv_loss_db: float | None,
    fixed_loss_db: float,
    min_hw_atten_db: float,
    extra_digital_db: float = 0.0,
) -> tuple[float, int, float]:
    """Return (hw_atten_db, digital_gain_q10, actual_equiv_loss_db) for one branch."""
    if equiv_loss_db is None or not math.isfinite(equiv_loss_db):
        return MAX_HW_ATTEN_DB, 0, float('inf')

    total_var_db = float(equiv_loss_db) - fixed_loss_db + float(extra_digital_db)
    if total_var_db < min_hw_atten_db:
        raise ValueError(
            f'Requested variable attenuation {total_var_db:.2f} dB is below '
            f'bench safety limit {min_hw_atten_db:.2f} dB'
        )
    hw_atten = min(MAX_HW_ATTEN_DB, round(total_var_db * 4.0) / 4.0)
    dig_db = max(0.0, total_var_db - hw_atten)
    q10 = 1024 if dig_db <= 1e-6 else max(1, min(1024, int(round(1024.0 * (10.0 ** (-dig_db / 20.0))))))
    if q10 < MIN_DIGITAL_Q10 and dig_db > 0.0:
        raise ValueError(f'Digital gain {q10}/1024 too small for {equiv_loss_db:.1f} dB')
    actual_dig_db = -20.0 * math.log10(q10 / 1024.0)
    actual_equiv = fixed_loss_db + hw_atten + actual_dig_db - float(extra_digital_db)
    return hw_atten, q10, round(actual_equiv, 3)


def _set_tx_attens(tx_ip: str, atten0_db: float, atten1_db: float):
    lr._dual_tx_attenuation(tx_ip, round(atten0_db * 4.0) / 4.0, round(atten1_db * 4.0) / 4.0)


def _read_rx_snapshot(rx_csr: link.BoardCSR, sample_rate: int) -> dict:
    b = link.CSR_BASE
    cmd = (
        'PHY=""; for d in /sys/bus/iio/devices/iio:device*; do '
        '[ "$(cat $d/name 2>/dev/null)" = "ad9361-phy" ] && PHY="$d" && break; done; '
        'printf "RX_VER=%s\\nRX_CLIP=%s\\nRX0_PWR=%s\\nRX1_PWR=%s\\n'
        'OFDM_ST=%s\\nSTF_CNT=%s\\nLTS_CNT=%s\\nCFO=%s\\nLSIG_CNT=%s\\n'
        'FCS_OK=%s\\nFCS_BAD=%s\\nSFO=%s\\nMIMO_CTRL=%s\\nMIMO_SNR=%s\\n'
        'RX0_GAIN=%s\\nRX1_GAIN=%s\\nRX0_RSSI=%s\\nRX1_RSSI=%s\\n" '
        f'"$(devmem 0x{b + 0x04:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + 0x24:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + lr.REG_RX_PWR_AVG:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + lr.REG_OFDM_RX1_PWR:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + 0x5C:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + 0x60:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + 0x64:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + 0x6C:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + link.REG_OFDM_LSIG_CNT:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + link.REG_OFDM_FCS_OK_CNT:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + link.REG_OFDM_FCS_BAD_CNT:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + link.REG_OFDM_SFO_STATUS:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + lr.REG_OFDM_MIMO_CTRL:08X} 32 2>/dev/null)" '
        f'"$(devmem 0x{b + lr.REG_OFDM_MIMO_SNR:08X} 32 2>/dev/null)" '
        '"$(cat $PHY/in_voltage0_hardwaregain 2>/dev/null)" '
        '"$(cat $PHY/in_voltage1_hardwaregain 2>/dev/null)" '
        '"$(cat $PHY/in_voltage0_rssi 2>/dev/null)" '
        '"$(cat $PHY/in_voltage1_rssi 2>/dev/null)"'
    )
    kv = lr.LongRangeHwController._parse_kv_lines(rx_csr._run_ssh(cmd))
    hi = lr.LongRangeHwController._hex_int
    rx0_pwr = hi(kv, 'RX0_PWR')
    rx1_pwr = hi(kv, 'RX1_PWR')
    ofdm_st = hi(kv, 'OFDM_ST')
    cfo_bam = lr._s20(hi(kv, 'CFO'))
    sfo_raw = hi(kv, 'SFO')
    omega = lr._s16(sfo_raw)
    mimo_snr = hi(kv, 'MIMO_SNR')
    mrc_q8 = (mimo_snr >> 16) & 0xFFFF
    return {
        'rx_version': f"0x{hi(kv, 'RX_VER'):08X}",
        'rx_clip_cnt': hi(kv, 'RX_CLIP'),
        'rx0_pwr_avg': rx0_pwr,
        'rx1_pwr_avg': rx1_pwr,
        'rx0_dbfs': round(10.0 * math.log10(max(rx0_pwr, 1) / (2048.0 ** 2)), 2),
        'rx1_dbfs': round(10.0 * math.log10(max(rx1_pwr, 1) / (2048.0 ** 2)), 2),
        'lts_locked': bool(ofdm_st & 0x2),
        'lts_score': (ofdm_st >> 4) & 0xFFFF,
        'stf_cnt': hi(kv, 'STF_CNT'),
        'lts_cnt': hi(kv, 'LTS_CNT'),
        'lsig_cnt': hi(kv, 'LSIG_CNT'),
        'fcs_ok_cnt': hi(kv, 'FCS_OK'),
        'fcs_bad_cnt': hi(kv, 'FCS_BAD'),
        'cfo_hz': round(cfo_bam * float(sample_rate) / 1048576.0, 1),
        'sfo_ppm_est': round(omega / 64.0 / (80.0 * 16384.0) * 1e6, 2),
        'mrc_gain_db': round(10.0 * math.log10(mrc_q8 / 256.0), 2) if mrc_q8 > 0 else 0.0,
        'rx0_hw_gain': kv.get('RX0_GAIN', ''),
        'rx1_hw_gain': kv.get('RX1_GAIN', ''),
        'rx0_rssi': kv.get('RX0_RSSI', ''),
        'rx1_rssi': kv.get('RX1_RSSI', ''),
    }


def _stop_remote_daemons(csr: link.BoardCSR, pid_file: str, json_file: str, err_file: str, proc_name: str) -> dict:
    out = csr._run_ssh(
        f'if [ -f {pid_file} ]; then '
        f'  PID=$(cat {pid_file}); '
        '  kill -INT "$PID" 2>/dev/null || true; '
        '  for i in 1 2 3 4 5 6 7 8; do kill -0 "$PID" 2>/dev/null || break; sleep 0.2; done; '
        '  kill -9 "$PID" 2>/dev/null || true; '
        'fi; '
        f'cat {json_file} 2>/dev/null || true; '
        f'rm -f {json_file} {err_file} {pid_file}; '
        f'killall -9 {proc_name} 2>/dev/null || true'
    )
    for line in out.splitlines():
        if line.strip().startswith('{'):
            return json.loads(line.strip())
    return {}


class BenchSession:
    """Manages two-board conducted video measurements with safe cleanup."""

    def __init__(self, tx_ip: str = link.DEFAULT_TX_IP, rx_ip: str = link.DEFAULT_RX_IP):
        self.tx_ip = tx_ip
        self.rx_ip = rx_ip
        self.sample_rate = 2_500_000
        self.freq_hz = 920_000_000.0
        self.tx_csr = link.BoardCSR(tx_ip)
        self.rx_csr = link.BoardCSR(rx_ip)
        self.tx_ver = self.tx_csr.read_version(force=True)
        self.rx_ver = self.rx_csr.read_version(force=True)
        if self.rx_ver != lr.VERSION_OFDM_RX_MIMO:
            raise RuntimeError(f'RX must run ofdm_rx_mimo (got 0x{self.rx_ver:08X})')
        self.tx_arm, self.rx_arm = lr._ensure_arm_binaries()

    def close(self):
        try:
            _set_tx_attens(self.tx_ip, MAX_HW_ATTEN_DB, MAX_HW_ATTEN_DB)
        except Exception:
            pass
        for csr in (self.tx_csr, self.rx_csr):
            try:
                csr.close()
            except Exception:
                pass

    def prepare_base_radio(self):
        _set_tx_attens(self.tx_ip, MAX_HW_ATTEN_DB, MAX_HW_ATTEN_DB)
        lr._deploy_daemon_binary(self.rx_csr, self.rx_arm, '/tmp/pluto_ofdm_rx_daemon', 'pluto_ofdm_rx_daemon')
        lr._deploy_daemon_binary(self.tx_csr, self.tx_arm, '/tmp/pluto_ofdm_tx_daemon', 'pluto_ofdm_tx_daemon')
        lr._configure_board_ad9361(
            self.rx_ip, self.sample_rate, self.freq_hz,
            tx_atten_db=None, rx_gain_db=55.0, gain_mode='manual', configure_rx1=True,
        )
        lr._configure_board_ad9361(
            self.tx_ip, self.sample_rate, self.freq_hz,
            tx_atten_db=MAX_HW_ATTEN_DB, rx_gain_db=None, mute_tx1=True,
        )

    def measure_idle_noise(self, gains: list[float]) -> list[dict]:
        _set_tx_attens(self.tx_ip, MAX_HW_ATTEN_DB, MAX_HW_ATTEN_DB)
        rows = []
        for g in gains:
            lr._configure_board_ad9361(
                self.rx_ip, self.sample_rate, self.freq_hz,
                tx_atten_db=None, rx_gain_db=float(g), gain_mode='manual', configure_rx1=True,
            )
            self.rx_csr.write_many([
                (link.REG_CTRL, 0x00000084),
                (link.REG_OFDM_CTRL, 0x00001901),
                (link.REG_OFDM_THRESH, (16 << 16) | 0x100B),
                (lr.REG_OFDM_MIMO_CTRL, 6),
                (link.REG_STAT_CTRL, 0x00000001),
            ])
            time.sleep(0.25)
            snap = _read_rx_snapshot(self.rx_csr, self.sample_rate)
            snap['rx_gain_setting_db'] = float(g)
            rows.append(snap)
            print(
                f"[idle] rx_gain={g:.0f} dB -> rx0={snap['rx0_dbfs']:.2f} dBFS "
                f"rx1={snap['rx1_dbfs']:.2f} dBFS clip={snap['rx_clip_cnt']}",
                flush=True,
            )
        return rows

    def run_point(
        self,
        *,
        label: str,
        mode: str,
        equiv_loss0_db: float | None,
        equiv_loss1_db: float | None,
        rx_gain_db: float = 71.0,
        gain_mode: str = 'manual',
        rx_freq_offset_hz: float = 0.0,
        extra_digital_db: float = 0.0,
        polar_cfr: bool = True,
        polar_clip_thresh: int = 0x4800,
        duration_s: float = 10.0,
        poll_interval_s: float = 0.5,
        step_cb=None,
        save_end_frame_path: Path | None = None,
    ) -> dict:
        if mode == 'alamouti' and self.tx_ver != lr.VERSION_OFDM_TX_MIMO:
            raise RuntimeError(f'Alamouti requires ofdm_tx_mimo (got 0x{self.tx_ver:08X})')
        if mode == 'siso' and self.tx_ver != lr.VERSION_OFDM_TRX_SISO:
            raise RuntimeError(f'SISO requires ofdm_trx_siso (got 0x{self.tx_ver:08X})')

        _set_tx_attens(self.tx_ip, MAX_HW_ATTEN_DB, MAX_HW_ATTEN_DB)
        if mode == 'alamouti':
            a0, g0, act0 = split_branch_loss(equiv_loss0_db, PATH1_FIXED_LOSS_DB, TX1_MIN_ATTEN_DB, extra_digital_db)
            a1, g1, act1 = split_branch_loss(equiv_loss1_db, PATH2_FIXED_LOSS_DB, TX2_MIN_ATTEN_DB, extra_digital_db)
        else:
            if extra_digital_db != 0.0 or equiv_loss1_db is not None:
                raise ValueError('SISO point expects single-branch TX1 only')
            a0, g0, act0 = split_branch_loss(equiv_loss0_db, PATH1_FIXED_LOSS_DB, TX1_MIN_ATTEN_DB, 0.0)
            a1, g1, act1 = MAX_HW_ATTEN_DB, 0, float('inf')

        # Configure RX LO / gain / mode
        lr._configure_board_ad9361(
            self.rx_ip, self.sample_rate, self.freq_hz + float(rx_freq_offset_hz),
            tx_atten_db=None, rx_gain_db=rx_gain_db, gain_mode=gain_mode, configure_rx1=True,
        )
        self.rx_csr.set_loopback(False)
        mimo_ctrl = 6 if mode == 'alamouti' else 4
        self.rx_csr.write_many([
            (link.REG_CTRL, 0x00000084),
            (link.REG_OFDM_CTRL, 0x00001901),
            (link.REG_OFDM_THRESH, (16 << 16) | 0x100B),
            (lr.REG_OFDM_MIMO_CTRL, mimo_ctrl),
            (link.REG_STAT_CTRL, 0x00000001),
        ])

        # Configure TX CSRs and DAC muxing
        self.tx_csr.set_loopback(False)
        if mode == 'alamouti':
            if self.tx_csr.read(REG_TX_STATUS) & 5:
                raise RuntimeError('Dual TX busy or underrun latched before point')
            trims_word = ((g1 & 0x7FF) << 16) | (g0 & 0x7FF)
            cfr_word = (0x8000 | (polar_clip_thresh & 0x7FFF)) if polar_cfr else 0
            self.tx_csr.write_many([(REG_TX_STATUS, 8), (REG_TX_TRIMS, trims_word), (REG_TX_CFR, cfr_word)])
            self.tx_csr._run_ssh(
                'set -e; for a in 0x79024418 0x79024458 0x79024498 0x790244d8; do '
                'devmem "$a" 32 2; done'
            )
            tx_opt = '--alamouti '
        else:
            ctrl = 0x00000289 if polar_cfr else 0x00000083
            self.tx_csr.write_many([
                (link.REG_CTRL, ctrl),
                (lr.REG_TX_CLIP_THRESH, polar_clip_thresh if polar_cfr else 0x00007FF0),
                (link.REG_OFDM_CTRL, 0x00001901),
                (link.REG_STAT_CTRL, 0x00000001),
            ])
            self.tx_csr._run_ssh('devmem 0x79024418 32 2; devmem 0x79024458 32 2')
            tx_opt = ''

        eng = lr.LongRangeVideoEngine(
            role='both',
            tx_ip=self.tx_ip,
            rx_ip=self.rx_ip,
            codec='h265',
            sample_rate=self.sample_rate,
            freq_hz=self.freq_hz,
            rate_mbps=6,
            tx_atten_db=70.0,
            rx_gain_db=rx_gain_db,
            gain_mode=gain_mode,
            mimo_mode=mode,
            polar_cfr=polar_cfr,
            polar_clip_thresh=polar_clip_thresh,
            bitrate_kbps=275,
            k_chunks=6,
            m_parity=3,
            tx_host=self.tx_ip,
            rx_tcp_host=self.rx_ip,
            hw_setup=False,
            auto_load_bitstream=False,
        )

        rx_snap_mid = {}
        tx_json = {}
        rx_json = {}
        try:
            self.rx_csr._run_ssh(
                'rm -f /tmp/pluto_lr_rx.json /tmp/pluto_lr_rx.err /tmp/pluto_lr_rx.pid; '
                '/tmp/pluto_ofdm_rx_daemon --tcp-listen 9901 --poll-us 200 '
                '</dev/null >/tmp/pluto_lr_rx.json 2>/tmp/pluto_lr_rx.err & '
                'echo $! >/tmp/pluto_lr_rx.pid'
            )
            self.tx_csr._run_ssh(
                'rm -f /tmp/pluto_lr_tx.json /tmp/pluto_lr_tx.err /tmp/pluto_lr_tx.pid; '
                f'/tmp/pluto_ofdm_tx_daemon {tx_opt}--udp-listen 9001 '
                '--rate 6 --gap-smp 128 --gap-us 0 '
                '</dev/null >/tmp/pluto_lr_tx.json 2>/tmp/pluto_lr_tx.err & '
                'echo $! >/tmp/pluto_lr_tx.pid'
            )
            time.sleep(0.15)
            _set_tx_attens(self.tx_ip, a0, a1)
            self.rx_csr.write(link.REG_STAT_CTRL, 0x00000001)

            eng.start()
            t0 = time.monotonic()
            next_poll = t0
            sampled_mid = False
            while time.monotonic() - t0 < duration_s:
                now = time.monotonic()
                elapsed = now - t0
                if (not sampled_mid) and elapsed >= max(2.0, duration_s * 0.7):
                    rx_snap_mid = _read_rx_snapshot(self.rx_csr, self.sample_rate)
                    sampled_mid = True
                if step_cb is not None and now >= next_poll:
                    step_cb(elapsed, eng, self)
                    next_poll = now + poll_interval_s
                time.sleep(0.05)
            rx_snap_end = _read_rx_snapshot(self.rx_csr, self.sample_rate)
            if save_end_frame_path is not None:
                eng.decoder.save_last_png(save_end_frame_path)
            metrics = eng.snapshot_metrics()
        finally:
            try:
                _set_tx_attens(self.tx_ip, MAX_HW_ATTEN_DB, MAX_HW_ATTEN_DB)
            except Exception:
                pass
            try:
                eng.stop()
            except Exception:
                pass
            try:
                tx_json = _stop_remote_daemons(
                    self.tx_csr, '/tmp/pluto_lr_tx.pid', '/tmp/pluto_lr_tx.json',
                    '/tmp/pluto_lr_tx.err', 'pluto_ofdm_tx_daemon',
                )
            except Exception:
                pass
            try:
                rx_json = _stop_remote_daemons(
                    self.rx_csr, '/tmp/pluto_lr_rx.pid', '/tmp/pluto_lr_rx.json',
                    '/tmp/pluto_lr_rx.err', 'pluto_ofdm_rx_daemon',
                )
            except Exception:
                pass
            try:
                if mode == 'alamouti':
                    self.tx_csr.write(lr.REG_OFDM_TX_CTRL, 0x04005D2C)
                else:
                    self.tx_csr.write_many([
                        (link.REG_CTRL, link.SAFE_CTRL_RESET),
                        (lr.REG_OFDM_TX_CTRL, 0x04005D24),
                    ])
                self.rx_csr.write_many([
                    (link.REG_CTRL, link.SAFE_CTRL_RESET),
                    (lr.REG_OFDM_MIMO_CTRL, 0x00000001),
                ])
            except Exception:
                pass

        fcs_ok = int(rx_json.get('fcs_ok_cnt', rx_snap_end.get('fcs_ok_cnt', 0)) or 0)
        fcs_bad = int(rx_json.get('fcs_bad_cnt', rx_snap_end.get('fcs_bad_cnt', 0)) or 0)
        tot_fcs = fcs_ok + fcs_bad
        per_pct = round(100.0 * fcs_bad / tot_fcs, 3) if tot_fcs else 100.0
        tx_st = tx_json.get('tx_status_raw', '0x00000000')
        tx_st_val = int(str(tx_st), 0)
        fec = metrics['fec']
        snap_use = rx_snap_mid or rx_snap_end
        row = {
            'label': label,
            'mode': mode,
            'equiv_loss0_db': None if not math.isfinite(act0) else act0,
            'equiv_loss1_db': None if not math.isfinite(act1) else act1,
            'extra_digital_db': round(extra_digital_db, 3),
            'tx1_atten_db': a0,
            'tx2_atten_db': a1,
            'gain0_q10': g0,
            'gain1_q10': g1,
            'rx_gain_db': rx_gain_db,
            'gain_mode': gain_mode,
            'rx_freq_offset_hz': rx_freq_offset_hz,
            'polar_cfr': polar_cfr,
            'duration_s': round(duration_s, 1),
            'tx_packets': int(metrics.get('tx_packets', 0)),
            'tx_daemon_pkts': int(tx_json.get('packets_tx', 0) or 0),
            'tx_complete_blocks': int(metrics.get('tx_complete_blocks', 0)),
            'fcs_ok': fcs_ok,
            'fcs_bad': fcs_bad,
            'fcs_per_pct': per_pct,
            'frames_decoded': int(metrics.get('rx_frames_decoded', 0)),
            'fps_live': float(metrics.get('rx_fps_live', 0.0)),
            'blocks_ok': int(fec.get('blocks_ok', 0)),
            'blocks_fec_recovered': int(fec.get('blocks_fec_recovered', 0)),
            'blocks_dropped': int(fec.get('blocks_dropped', 0)),
            'blocks_crc_err': int(fec.get('blocks_crc_err', 0)),
            'max_frame_gap_s': metrics.get('max_frame_gap_s'),
            'rx0_dbfs': snap_use.get('rx0_dbfs'),
            'rx1_dbfs': snap_use.get('rx1_dbfs'),
            'rx_clip_cnt': rx_snap_end.get('rx_clip_cnt'),
            'mrc_gain_db': snap_use.get('mrc_gain_db'),
            'cfo_hz': snap_use.get('cfo_hz'),
            'sfo_ppm_est': snap_use.get('sfo_ppm_est'),
            'rx0_hw_gain_actual': snap_use.get('rx0_hw_gain'),
            'rx1_hw_gain_actual': snap_use.get('rx1_hw_gain'),
            'tx_status_raw': tx_st,
            'underrun_or_rej': bool(tx_st_val & 0xC) if mode == 'alamouti' else False,
            'video_ok': (
                int(metrics.get('rx_frames_decoded', 0)) > 0
                and int(fec.get('blocks_dropped', 0)) == 0
                and int(fec.get('blocks_crc_err', 0)) == 0
            ),
        }
        print(
            f"[{label}] L0={row['equiv_loss0_db']} L1={row['equiv_loss1_db']} "
            f"rx_gain={rx_gain_db}({gain_mode}) off={rx_freq_offset_hz:+.0f}Hz -> "
            f"frames={row['frames_decoded']} ({row['fps_live']:.1f}fps) "
            f"FCS={fcs_ok}/{fcs_bad} ({per_pct:.2f}%) "
            f"fec_rec={row['blocks_fec_recovered']} drop={row['blocks_dropped']} "
            f"rx={row['rx0_dbfs']}/{row['rx1_dbfs']}dBFS clip={row['rx_clip_cnt']} st={tx_st}",
            flush=True,
        )
        return row


def _append_jsonl_and_csv(outdir: Path, row: dict):
    outdir.mkdir(parents=True, exist_ok=True)
    jpath = outdir / 'measurements.jsonl'
    with jpath.open('a') as fh:
        fh.write(json.dumps(row) + '\n')
    rows = [json.loads(line) for line in jpath.read_text().splitlines() if line.strip()]
    cpath = outdir / 'measurements.csv'
    with cpath.open('w', newline='') as fh:
        w = csv.DictWriter(fh, fieldnames=list(rows[0].keys()))
        w.writeheader()
        w.writerows(rows)


def compute_power_tables(measured_thresholds: dict) -> tuple[list[dict], list[dict]]:
    """Compute 10 km & 15 km power budgets and altitude/elevation geometry tables."""
    # Measured 920 MHz 1T1R SISO and diagonal-cable 2T2R thresholds come directly from
    # hardware. In real OTA (full-rank 2x2), adding the second RX antenna adds +2.5 dB
    # conservative aperture/combining gain (measured OTA 1x2 MRC anchor).
    siso_920 = measured_thresholds['siso_920_db']
    mrc_920 = measured_thresholds['mrc_920_ota_db']
    ala_eq_920 = measured_thresholds['alamouti_eq_ota_920_db']
    ala_dual_920 = measured_thresholds['alamouti_per_pa_ota_920_db']

    # At 2.45 GHz, reuse the conservative 2026-12-14 SISO 103.0 dB anchor (RX 55 dB).
    siso_2450 = 103.0
    mrc_2450 = siso_2450 + budget.MRC_GAIN_DB
    ala_eq_2450 = siso_2450 + (ala_eq_920 - siso_920)
    ala_dual_2450 = siso_2450 + (ala_dual_920 - siso_920)

    modes = [
        ('1T1R SISO', 1, siso_920, siso_2450),
        ('1T2R MRC', 1, mrc_920, mrc_2450),
        ('2T2R Alamouti (equal total P_tx)', 2, ala_eq_920, ala_eq_2450),
        ('2T2R Alamouti (2x independent PAs)', 2, ala_dual_920, ala_dual_2450),
    ]
    ant_combos = [
        ('2+6 dBi (UAV omni + ground patch)', 2.0, 6.0),
        ('2+14 dBi (UAV omni + ground panel)', 2.0, 14.0),
        ('6+14 dBi (UAV directional + ground panel)', 6.0, 14.0),
        ('14+14 dBi (Dual directional panels)', 14.0, 14.0),
    ]
    cable_loss = 2.0  # 1 dB TX + 1 dB RX feedline/connector loss

    power_rows = []
    for freq_mhz in (920.0, 2450.0):
        for dist_km in (10.0, 15.0):
            fspl = budget.fspl_db(freq_mhz, dist_km)
            for mode_name, n_tx, loss_920, loss_2450 in modes:
                ref_loss = loss_920 if freq_mhz < 1500 else loss_2450
                # Nominal sensitivity at PlutoSky reference PA (+15.8 dBm for 1x PA;
                # for 2x independent PAs, ref_loss is relative to per-PA +15.8 dBm,
                # whereas equal-total-P_tx is relative to +15.8 dBm total).
                p_ref_total_dbm = budget.P_TX_DBM + (3.01 if 'independent' in mode_name else 0.0)
                sens_eff_dbm = p_ref_total_dbm - ref_loss
                for ant_label, g_tx, g_rx in ant_combos:
                    for margin_db in (6.0, 10.0, 15.0, 20.0):
                        req_path = fspl + margin_db + cable_loss - g_tx - g_rx
                        delta_vs_plutosky_db = req_path - ref_loss
                        req_total_dbm = p_ref_total_dbm + delta_vs_plutosky_db
                        req_per_chain_dbm = req_total_dbm - (10.0 * math.log10(n_tx))
                        req_total_mw = 10.0 ** (req_total_dbm / 10.0)
                        req_chain_mw = 10.0 ** (req_per_chain_dbm / 10.0)
                        eirp_dbm = req_total_dbm + g_tx - 1.0  # 1 dB TX cable loss
                        p_rx_dbm = eirp_dbm - fspl - margin_db - 1.0 + g_rx
                        if delta_vs_plutosky_db <= 0.0:
                            hw_note = f'PlutoSky bare PA ({-delta_vs_plutosky_db:.1f} dB spare)'
                        elif req_per_chain_dbm <= 27.0:
                            hw_note = 'External 0.5 W PA'
                        elif req_per_chain_dbm <= 33.0:
                            hw_note = 'External 2 W PA'
                        else:
                            hw_note = 'High-power PA / >2 W'
                        power_rows.append({
                            'freq_mhz': int(freq_mhz),
                            'distance_km': dist_km,
                            'fspl_db': round(fspl, 2),
                            'mode': mode_name,
                            'n_tx': n_tx,
                            'antennas': ant_label,
                            'g_tx_dbi': g_tx,
                            'g_rx_dbi': g_rx,
                            'cable_loss_db': cable_loss,
                            'fade_margin_db': margin_db,
                            'measured_budget_db': round(ref_loss, 1),
                            'required_loss_budget_db': round(req_path, 1),
                            'delta_vs_bare_plutosky_db': round(delta_vs_plutosky_db, 1),
                            'req_tx_per_chain_dbm': round(req_per_chain_dbm, 1),
                            'req_tx_per_chain_mw': round(req_chain_mw, 1),
                            'req_tx_total_dbm': round(req_total_dbm, 1),
                            'req_tx_total_mw': round(req_total_mw, 1),
                            'eirp_dbm': round(eirp_dbm, 1),
                            'p_rx_at_margin_dbm': round(p_rx_dbm, 1),
                            'sens_ref_dbm': round(sens_eff_dbm, 1),
                            'hw_class': hw_note,
                        })

    # Altitude / elevation difference table
    alt_rows = []
    for freq_mhz in (920.0, 2450.0):
        lam = budget.SPEED_OF_LIGHT / (freq_mhz * 1e6)
        for horiz_km in (10.0, 15.0):
            fspl_flat = budget.fspl_db(freq_mhz, horiz_km)
            for alt_m in (0.0, 500.0, 1000.0, 2000.0, 3000.0):
                slant_km = math.hypot(horiz_km, alt_m / 1000.0)
                fspl_slant = budget.fspl_db(freq_mhz, slant_km)
                elev_deg = math.degrees(math.atan2(alt_m / 1000.0, horiz_km))
                r_f1_m = math.sqrt(lam * (slant_km * 1000.0) / 4.0)
                alt_rows.append({
                    'freq_mhz': int(freq_mhz),
                    'horiz_km': horiz_km,
                    'delta_h_m': int(alt_m),
                    'slant_km': round(slant_km, 3),
                    'elev_deg': round(elev_deg, 2),
                    'extra_fspl_db': round(fspl_slant - fspl_flat, 3),
                    'fresnel_f1_mid_m': round(r_f1_m, 1),
                })

    return power_rows, alt_rows


def _pick_threshold(rows: list[dict], mode: str, rx_gain: float, extra_dig: float = 0.0) -> float:
    pts = [
        r for r in rows
        if r['mode'] == mode
        and abs(r['rx_gain_db'] - rx_gain) < 0.5
        and abs(r['extra_digital_db'] - extra_dig) < 0.2
        and r['label'].startswith('sweep_')
        and r['video_ok']
    ]
    if not pts:
        raise ValueError(f'No passing sweep points for {mode} rx_gain={rx_gain} extra={extra_dig}')
    return max(float(r['equiv_loss0_db']) for r in pts)


def analyze_and_plot(outdir: Path):
    jpath = outdir / 'measurements.jsonl'
    rows = [json.loads(line) for line in jpath.read_text().splitlines() if line.strip()]

    # Identify optimal RX gain used in the main sweeps
    opt_gain = 71.0
    siso_920 = _pick_threshold(rows, 'siso', opt_gain, 0.0)
    ala_dual_diag = _pick_threshold(rows, 'alamouti', opt_gain, 0.0)
    ala_eq_diag = _pick_threshold(rows, 'alamouti', opt_gain, 3.01)
    # In real full-rank 2x2 OTA (unlike isolated diagonal bench cables where H12=H21=0),
    # both RX antennas collect every TX signal (+2.5 dB conservative OTA MRC aperture gain).
    ota_rx2_gain = budget.MRC_GAIN_DB
    thresholds = {
        'rx_gain_opt_db': opt_gain,
        'siso_920_db': siso_920,
        'alamouti_eq_diag_920_db': ala_eq_diag,
        'alamouti_per_pa_diag_920_db': ala_dual_diag,
        'ota_rx2_aperture_gain_db': ota_rx2_gain,
        'mrc_920_ota_db': siso_920 + ota_rx2_gain,
        'alamouti_eq_ota_920_db': ala_eq_diag + ota_rx2_gain,
        'alamouti_per_pa_ota_920_db': ala_dual_diag + ota_rx2_gain,
        'alamouti_diag_dual_vs_siso_db': round(ala_dual_diag - siso_920, 2),
        'alamouti_diag_eq_vs_siso_db': round(ala_eq_diag - siso_920, 2),
    }

    power_rows, alt_rows = compute_power_tables(thresholds)
    with (outdir / 'power_10km_15km.csv').open('w', newline='') as fh:
        w = csv.DictWriter(fh, fieldnames=list(power_rows[0].keys()))
        w.writeheader()
        w.writerows(power_rows)
    with (outdir / 'altitude_geometry.csv').open('w', newline='') as fh:
        w = csv.DictWriter(fh, fieldnames=list(alt_rows[0].keys()))
        w.writeheader()
        w.writerows(alt_rows)
    (outdir / 'thresholds.json').write_text(json.dumps(thresholds, indent=2) + '\n')

    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt

    # Plot 1: 920 MHz sensitivity curves (1T1R SISO vs 2T2R Alamouti matched vs per-PA)
    fig, ax = plt.subplots(figsize=(8.2, 4.8), dpi=150)
    series = [
        ('1T1R SISO (RX 71 dB)', 'siso', 71.0, 0.0, 'o--', '#4852BA'),
        ('2T2R Alamouti equal P_tx (RX 71 dB)', 'alamouti', 71.0, 3.01, 's-.', '#C27C1B'),
        ('2T2R Alamouti 2x PA (RX 71 dB)', 'alamouti', 71.0, 0.0, '^-', '#2AA16E'),
        ('2T2R Alamouti 2x PA (RX 55 dB)', 'alamouti', 55.0, 0.0, 'd:', '#901E66'),
    ]
    for title, mode, rg, ex, fmt, col in series:
        pts = sorted(
            [r for r in rows if r['mode'] == mode and abs(r['rx_gain_db'] - rg) < 0.5
             and abs(r['extra_digital_db'] - ex) < 0.2 and r['label'].startswith('sweep_')],
            key=lambda x: x['equiv_loss0_db'],
        )
        if not pts:
            continue
        xs = [p['equiv_loss0_db'] for p in pts]
        ys = [max(p['fcs_per_pct'], 0.02) for p in pts]
        ax.semilogy(xs, ys, fmt, color=col, linewidth=1.8, markersize=6, label=title)
    ax.axvline(111.72, color='#555555', linestyle='--', linewidth=1.1, label='10 km FSPL (920 MHz, 111.7 dB)')
    ax.axvline(115.24, color='#000000', linestyle=':', linewidth=1.2, label='15 km FSPL (920 MHz, 115.2 dB)')
    ax.set_xlabel('Equivalent path loss (dB, 0 dBi reference)')
    ax.set_ylabel('FCS packet error rate (%)')
    ax.set_title('920 MHz 2.5 MSPS BPSK 1/2 (720p15 H.265 + GF(256) 6+3): 2T2R vs 1T1R')
    ax.set_ylim(0.015, 120)
    ax.grid(True, which='both', alpha=0.3)
    ax.legend(loc='upper left', fontsize=8.5)
    fig.tight_layout()
    fig.savefig(outdir / 'sensitivity_curves_920mhz.png')
    plt.close(fig)

    # Plot 2: High TX-RX difference (branch imbalance at 106 & 112 dB + LO offset)
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(11.0, 4.3), dpi=150)
    imb112 = [r for r in rows if r['label'].startswith('imb_')]
    imb106 = [r for r in rows if r['label'].startswith('imb106_')]
    if imb112:
        labels = [r['label'].replace('imb_', '') for r in imb112]
        xs = np.arange(len(imb112))
        w = 0.38 if imb106 else 0.6
        if imb106 and len(imb106) == len(imb112):
            ax1.bar(xs - w / 2, [r['fcs_per_pct'] for r in imb106], width=w, color='#2AA16E', label='Ch0 @ 106 dB (margin)')
            ax1.bar(xs + w / 2, [r['fcs_per_pct'] for r in imb112], width=w, color='#C27C1B', label='Ch0 @ 112 dB (edge)')
            ax1.legend(loc='upper left', fontsize=8)
        else:
            ax1.bar(xs, [r['fcs_per_pct'] for r in imb112], width=w, color='#2AA16E')
        ax1.set_xticks(xs)
        ax1.set_xticklabels(labels, rotation=25, ha='right', fontsize=8)
        ax1.set_ylabel('FCS PER (%)')
        ax1.set_title('Asymmetric branch loss (Ch1 weakened)')
        ax1.grid(True, axis='y', alpha=0.3)
    cfo = sorted([r for r in rows if r['label'].startswith('cfo_')], key=lambda x: x['rx_freq_offset_hz'])
    if cfo:
        xs = [r['rx_freq_offset_hz'] / 1000.0 for r in cfo]
        ys = [r['fcs_per_pct'] for r in cfo]
        ax2.plot(xs, ys, 'o-', color='#901E66', linewidth=1.8)
        ax2.set_xlabel('RX LO offset vs TX (kHz)')
        ax2.set_ylabel('FCS PER (%)')
        ax2.set_title('TX-RX LO frequency offset tolerance (2.5 MSPS)')
        ax2.grid(True, alpha=0.3)
    fig.tight_layout()
    fig.savefig(outdir / 'branch_imbalance_and_cfo.png')
    plt.close(fig)

    print('THRESHOLDS:', json.dumps(thresholds, indent=2))


def _parse_gain_db(val: str) -> float | None:
    try:
        return float(str(val).split()[0])
    except (ValueError, IndexError):
        return None


def _set_rx_channel_gain(rx_ip: str, channel: int, gain_db: float):
    subprocess.run(
        ['iio_attr', '-u', f'ip:{rx_ip}', '-i', '-c', 'ad9361-phy',
         f'voltage{channel}', 'hardwaregain', f'{gain_db:.1f}'],
        check=True, capture_output=True, timeout=5,
    )


# (start_s, phase, rx0_gain_db, rx1_gain_db)
FADE_DUEL_SCHEDULE = (
    (0.0, 'baseline', 71.0, 71.0),
    (12.0, 'fade_rx0_-51dB', 20.0, 71.0),
    (24.0, 'fade_rx1_-51dB', 71.0, 20.0),
    (34.0, 'recovered', 71.0, 71.0),
)


def _phase_window(phase: str) -> tuple[float, float]:
    starts = [s[0] for s in FADE_DUEL_SCHEDULE]
    i = [s[1] for s in FADE_DUEL_SCHEDULE].index(phase)
    return starts[i], starts[i + 1]


def _windowed_rate(t: list[float], cum: list[float], window_s: float) -> list[float]:
    """Trailing-window derivative of a cumulative counter; drops to 0 when the counter stalls."""
    out, j = [], 0
    for i in range(len(t)):
        while t[i] - t[j] > window_s:
            j += 1
        dt = t[i] - t[j]
        out.append((cum[i] - cum[j]) / dt if dt > 0 else 0.0)
    return out


def _window_stats(rows: list[dict], t0: float, t1: float) -> dict:
    """Frames decoded and FCS counts that landed inside [t0, t1) of a polled time series."""
    before = [r for r in rows if float(r['t_s']) < t0]
    inside = [r for r in rows if t0 <= float(r['t_s']) < t1]
    if not inside:
        return {'frames': 0, 'fps': 0.0, 'fcs_ok': 0, 'fcs_bad': 0}
    f0 = int(before[-1]['frames_decoded']) if before else 0
    t_ref = float(before[-1]['t_s']) if before else 0.0
    frames = int(inside[-1]['frames_decoded']) - f0
    span = float(inside[-1]['t_s']) - t_ref
    return {
        'frames': frames,
        'fps': frames / span if span > 0 else 0.0,
        'fcs_ok': sum(int(r['fcs_ok_delta']) for r in inside),
        'fcs_bad': sum(int(r['fcs_bad_delta']) for r in inside),
    }


def run_live_fade_duel(sess: BenchSession, mode: str, outdir: Path, duration_s: float = 45.0) -> dict:
    """Run an uninterrupted 45 s stream with -51 dB sequential RX branch blackouts."""
    outdir.mkdir(parents=True, exist_ok=True)
    ts_rows = []
    state = {'phase_idx': 0, 'prev_ok': None, 'prev_bad': None, 'mid_saved': False, 'fade0_frames': None}
    schedule = FADE_DUEL_SCHEDULE
    mid_frame_path = outdir / f'frame_fade_duel_{mode}_b1.png'
    end_frame_path = outdir / f'frame_fade_duel_{mode}_end.png'
    for p in (mid_frame_path, end_frame_path):
        p.unlink(missing_ok=True)

    def on_step(elapsed: float, eng, s: BenchSession):
        idx = state['phase_idx']
        if idx + 1 < len(schedule) and elapsed >= schedule[idx + 1][0]:
            idx += 1
            state['phase_idx'] = idx
            _, ph, g0, g1 = schedule[idx]
            _set_rx_channel_gain(s.rx_ip, 0, g0)
            _set_rx_channel_gain(s.rx_ip, 1, g1)
            print(f"  [fade_duel/{mode} t={elapsed:4.1f}s] -> {ph} (RX0={g0:.0f}dB, RX1={g1:.0f}dB)", flush=True)
        _, ph, _, _ = schedule[state['phase_idx']]
        if ph == 'fade_rx0_-51dB' and not state['mid_saved']:
            fade_start = _phase_window(ph)[0]
            n = int(eng.decoder.frames_decoded)
            # save_last_png returns stale frames, so require a decode after the 2 s in-flight flush.
            if state['fade0_frames'] is None and elapsed >= fade_start + 2.0:
                state['fade0_frames'] = n
            if (elapsed >= fade_start + 8.0 and state['fade0_frames'] is not None
                    and n > state['fade0_frames'] and eng.decoder.save_last_png(mid_frame_path)):
                state['mid_saved'] = True
        snap = _read_rx_snapshot(s.rx_csr, s.sample_rate)
        ok = int(snap['fcs_ok_cnt'])
        bad = int(snap['fcs_bad_cnt'])
        if state['prev_ok'] is None or ok < state['prev_ok'] or bad < state['prev_bad']:
            dok, dbad = ok, bad
        else:
            dok, dbad = ok - state['prev_ok'], bad - state['prev_bad']
        state['prev_ok'], state['prev_bad'] = ok, bad
        tot = dok + dbad
        asm = eng.assembler.get_stage_snapshot()
        ts_rows.append({
            't_s': round(elapsed, 2),
            'mode': mode,
            'phase': ph,
            'rx0_hw_gain_db': _parse_gain_db(snap['rx0_hw_gain']),
            'rx1_hw_gain_db': _parse_gain_db(snap['rx1_hw_gain']),
            'rx0_dbfs': snap['rx0_dbfs'],
            'rx1_dbfs': snap['rx1_dbfs'],
            'frames_decoded': int(eng.decoder.frames_decoded),
            'fps_live': round(float(eng.decoder.fps_estimate()), 2),
            'fcs_ok_delta': dok,
            'fcs_bad_delta': dbad,
            'per_interval_pct': round(100.0 * dbad / tot, 2) if tot else 0.0,
            'blocks_ok': int(asm['blocks_ok']),
            'blocks_fec_recovered': int(asm['blocks_fec_recovered']),
            'blocks_dropped': int(asm['blocks_dropped']),
        })

    summary = sess.run_point(
        label=f'fade_duel_{mode}',
        mode=mode,
        equiv_loss0_db=106.0,
        equiv_loss1_db=106.0 if mode == 'alamouti' else None,
        rx_gain_db=71.0,
        duration_s=duration_s,
        poll_interval_s=0.5,
        step_cb=on_step,
        save_end_frame_path=end_frame_path,
    )
    csv_path = outdir / f'fade_duel_{mode}.csv'
    with csv_path.open('w', newline='') as fh:
        w = csv.DictWriter(fh, fieldnames=list(ts_rows[0].keys()))
        w.writeheader()
        w.writerows(ts_rows)
    summary['timeseries_csv'] = str(csv_path)
    summary['mid_frame_png'] = str(mid_frame_path) if mid_frame_path.is_file() else ''
    summary['end_frame_png'] = str(end_frame_path) if end_frame_path.is_file() else ''
    (outdir / f'fade_duel_{mode}_summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    return summary


def run_live_agc_flight_ramp(sess: BenchSession, outdir: Path, duration_s: float = 32.0) -> dict:
    """Step TX attenuation mid-stream across 85 -> 93 -> 101 -> 108 dB under slow_attack AGC."""
    outdir.mkdir(parents=True, exist_ok=True)
    ts_rows = []
    state = {'step_idx': 0, 'prev_ok': None, 'prev_bad': None}
    steps = [
        (0.0, 85.0),
        (8.0, 93.0),
        (16.0, 101.0),
        (24.0, 108.0),
    ]

    def on_step(elapsed: float, eng, s: BenchSession):
        idx = state['step_idx']
        if idx + 1 < len(steps) and elapsed >= steps[idx + 1][0]:
            idx += 1
            state['step_idx'] = idx
            loss = steps[idx][1]
            a0 = loss - PATH1_FIXED_LOSS_DB
            a1 = loss - PATH2_FIXED_LOSS_DB
            _set_tx_attens(s.tx_ip, a0, a1)
            print(f"  [agc_ramp t={elapsed:4.1f}s] -> equiv_loss={loss:.1f} dB (tx_atten={a0:.1f}/{a1:.1f})", flush=True)
        loss = steps[state['step_idx']][1]
        snap = _read_rx_snapshot(s.rx_csr, s.sample_rate)
        ok = int(snap['fcs_ok_cnt'])
        bad = int(snap['fcs_bad_cnt'])
        if state['prev_ok'] is None or ok < state['prev_ok'] or bad < state['prev_bad']:
            dok, dbad = ok, bad
        else:
            dok, dbad = ok - state['prev_ok'], bad - state['prev_bad']
        state['prev_ok'], state['prev_bad'] = ok, bad
        tot = dok + dbad
        asm = eng.assembler.get_stage_snapshot()
        ts_rows.append({
            't_s': round(elapsed, 2),
            'equiv_loss_db': loss,
            'rx0_hw_gain_db': _parse_gain_db(snap['rx0_hw_gain']),
            'rx1_hw_gain_db': _parse_gain_db(snap['rx1_hw_gain']),
            'rx0_dbfs': snap['rx0_dbfs'],
            'rx1_dbfs': snap['rx1_dbfs'],
            'frames_decoded': int(eng.decoder.frames_decoded),
            'fps_live': round(float(eng.decoder.fps_estimate()), 2),
            'per_interval_pct': round(100.0 * dbad / tot, 2) if tot else 0.0,
            'blocks_dropped': int(asm['blocks_dropped']),
        })

    summary = sess.run_point(
        label='agc_flight_ramp',
        mode='alamouti',
        equiv_loss0_db=85.0,
        equiv_loss1_db=85.0,
        rx_gain_db=55.0,
        gain_mode='slow_attack',
        duration_s=duration_s,
        poll_interval_s=0.5,
        step_cb=on_step,
    )
    csv_path = outdir / 'agc_flight_ramp.csv'
    with csv_path.open('w', newline='') as fh:
        w = csv.DictWriter(fh, fieldnames=list(ts_rows[0].keys()))
        w.writeheader()
        w.writerows(ts_rows)
    (outdir / 'agc_flight_ramp_summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    return summary


def run_real_distance_proofs(sess: BenchSession, outdir: Path) -> list[dict]:
    """Run 30 s sustained 720p15 proofs at real deployable 10 km and 15 km path losses."""
    outdir.mkdir(parents=True, exist_ok=True)
    cases = [
        ('proof_10km_10db', 107.7, '10 km (920 MHz, 2+14 dBi, 10 dB margin)'),
        ('proof_15km_10db', 111.2, '15 km (920 MHz, 2+14 dBi, 10 dB margin)'),
        ('proof_15km_15db', 112.2, '15 km (920 MHz, 6+14 dBi, 15 dB margin)'),
    ]
    out = []
    for tag, loss, desc in cases:
        f_png = outdir / f'frame_{tag}.png'
        f_png.unlink(missing_ok=True)
        row = sess.run_point(
            label=tag,
            mode='alamouti',
            equiv_loss0_db=loss,
            equiv_loss1_db=loss,
            rx_gain_db=71.0,
            duration_s=30.0,
            save_end_frame_path=f_png,
        )
        row['scenario'] = desc
        row['frame_png'] = str(f_png) if f_png.is_file() else ''
        out.append(row)
    (outdir / 'distance_proofs.json').write_text(json.dumps(out, indent=2) + '\n')
    return out


PUBLISHED_DATA_FILES = (
    'measurements.csv', 'thresholds.json', 'power_10km_15km.csv', 'altitude_geometry.csv',
    'sensitivity_curves_920mhz.png', 'fade_duel_alamouti.csv', 'fade_duel_siso.csv', 'agc_flight_ramp.csv',
)


def _strip_host_paths(obj):
    if isinstance(obj, dict):
        return {k: _strip_host_paths(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_strip_host_paths(v) for v in obj]
    if isinstance(obj, str) and obj.startswith('/'):
        return Path(obj).name
    return obj


def make_proof_assets(outdir: Path, assets_dir: Path):
    """Build publication-grade tracked figures in reports/rf-demos/assets/long-range-10km-15km/."""
    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt

    assets_dir.mkdir(parents=True, exist_ok=True)
    thresholds = json.loads((outdir / 'thresholds.json').read_text())
    power_rows = list(csv.DictReader((outdir / 'power_10km_15km.csv').open()))
    alt_rows = list(csv.DictReader((outdir / 'altitude_geometry.csv').open()))
    meas_rows = [json.loads(l) for l in (outdir / 'measurements.jsonl').read_text().splitlines() if l.strip()]

    # Figure 1: Live 45 s Fade Duel (1T1R SISO vs 2T2R Alamouti)
    duel_ala = list(csv.DictReader((outdir / 'fade_duel_alamouti.csv').open()))
    duel_siso = list(csv.DictReader((outdir / 'fade_duel_siso.csv').open()))
    sum_ala = json.loads((outdir / 'fade_duel_alamouti_summary.json').read_text())
    sum_siso = json.loads((outdir / 'fade_duel_siso_summary.json').read_text())
    fade0 = _phase_window('fade_rx0_-51dB')
    fade1 = _phase_window('fade_rx1_-51dB')
    win = {
        (m, k): _window_stats(rows, *span)
        for m, rows in (('ala', duel_ala), ('siso', duel_siso))
        for k, span in (('f0', fade0), ('f1', fade1))
    }

    def _rates(rows):
        t = [float(r['t_s']) for r in rows]
        frames = [float(r['frames_decoded']) for r in rows]
        ok_cum = np.cumsum([float(r['fcs_ok_delta']) for r in rows]).tolist()
        return t, _windowed_rate(t, frames, 2.0), _windowed_rate(t, ok_cum, 2.0)

    t_a, fps_a, pkt_a = _rates(duel_ala)
    t_s, fps_s, pkt_s = _rates(duel_siso)

    fig, (ax1, ax2, ax3) = plt.subplots(3, 1, figsize=(10.0, 7.6), sharex=True, dpi=160)
    for ax in (ax1, ax2, ax3):
        ax.axvspan(*fade0, color='#ffcccc', alpha=0.38, label='RX0 fade (gain 71 -> 20 dB)' if ax is ax1 else None)
        ax.axvspan(*fade1, color='#ffe8cc', alpha=0.45, label='RX1 fade (gain 71 -> 20 dB)' if ax is ax1 else None)
        ax.grid(True, alpha=0.28)

    ax1.plot(t_a, [float(r['rx0_dbfs']) for r in duel_ala], '-', color='#4852BA', lw=1.4, label='2T2R RX0')
    ax1.plot(t_a, [float(r['rx1_dbfs']) for r in duel_ala], '-', color='#2AA16E', lw=1.4, label='2T2R RX1')
    ax1.plot(t_s, [float(r['rx0_dbfs']) for r in duel_siso], '--', color='#901E66', lw=1.3, label='1T1R SISO RX0')
    ax1.set_ylabel('RX power (dBFS)')
    ax1.set_title('Live 45 s Branch-Fade Duel @ 920 MHz, 106 dB Path Loss (2T2R Alamouti vs 1T1R SISO)')
    ax1.legend(loc='lower left', ncol=3, fontsize=7.5)

    ax2.plot(t_a, fps_a, '-', color='#2AA16E', lw=2.2,
             label=f"2T2R Alamouti ({sum_ala['frames_decoded']} frames, {sum_ala['blocks_dropped']} drops, "
                   f"max gap {sum_ala['max_frame_gap_s']:.2f} s)")
    ax2.plot(t_s, fps_s, '--', color='#901E66', lw=2.0,
             label=f"1T1R SISO ({sum_siso['frames_decoded']} frames, {sum_siso['blocks_dropped']} drops, "
                   f"max gap {sum_siso['max_frame_gap_s']:.2f} s)")
    ax2.set_ylabel('Decoded FPS (2 s window)')
    ax2.set_ylim(-1.0, 24.0)
    ax2.legend(loc='upper left', fontsize=7.5)
    s0, a0, a1 = win[('siso', 'f0')], win[('ala', 'f0')], win[('ala', 'f1')]
    mid0 = 0.5 * (fade0[0] + fade0[1])
    mid1 = 0.5 * (fade1[0] + fade1[1])
    ax2.annotate(f"1T1R in RX0 fade:\n{s0['frames']} frames ({s0['fps']:.1f} fps)",
                 xy=(mid0, max(s0['fps'], 0.0)), xytext=(fade0[0] + 0.3, 4.0),
                 arrowprops=dict(arrowstyle='->', color='#b2182b'), fontsize=8, color='#b2182b', fontweight='bold')
    ax2.annotate(f"2T2R in RX0 / RX1 fades:\n{a0['fps']:.1f} / {a1['fps']:.1f} fps",
                 xy=(mid1, a1['fps']), xytext=(fade1[1] + 0.5, 4.0),
                 arrowprops=dict(arrowstyle='->', color='#1b7837'), fontsize=8, color='#1b7837', fontweight='bold')

    ax3.plot(t_a, pkt_a, '-', color='#2AA16E', lw=2.0,
             label=f"2T2R Alamouti (FCS {sum_ala['fcs_ok']}/{sum_ala['fcs_bad']}, {sum_ala['fcs_per_pct']:.2f}% PER)")
    ax3.plot(t_s, pkt_s, '--', color='#901E66', lw=1.8,
             label=f"1T1R SISO (FCS {sum_siso['fcs_ok']}/{sum_siso['fcs_bad']}, {sum_siso['fcs_per_pct']:.2f}% PER)")
    ax3.set_ylabel('FCS-OK packets/s')
    ax3.set_xlabel('Elapsed stream time (s)')
    ax3.set_ylim(bottom=-2)
    ax3.legend(loc='lower left', fontsize=7.5)

    fig.tight_layout()
    fig.savefig(assets_dir / 'fig1_live_fade_duel_1t1r_vs_2t2r.png')
    plt.close(fig)

    # Figure 2: 2x2 Contact sheet of real RF-decoded 720p frames
    dist_proofs = json.loads((outdir / 'distance_proofs.json').read_text())
    cards = []
    for p in dist_proofs:
        gap = p.get('max_frame_gap_s')
        cards.append((
            p['frame_png'],
            p['scenario'],
            f"Loss {p['equiv_loss0_db']:.1f} dB | {p['frames_decoded']} frames in {p['duration_s']:.0f} s "
            f"({p['frames_decoded'] / p['duration_s']:.1f} fps avg)"
            + (f", max gap {gap:.2f} s" if gap is not None else '') + "\n"
            f"FCS {p['fcs_ok']}/{p['fcs_bad']} ({p['fcs_per_pct']:.2f}% PER) | Drops: {p['blocks_dropped']}",
        ))
    mid_ok = bool(sum_ala['mid_frame_png']) and a0['frames'] > 0
    cards.append((
        sum_ala['mid_frame_png'],
        'Decoded During RX0 Blackout (-51 dB, 2T2R Alamouti)' if mid_ok
        else 'No Frame Decoded During RX0 Blackout (2T2R Alamouti)',
        f"{a0['frames']} frames in the {fade0[1] - fade0[0]:.0f} s RX0 fade | 45 s total: {sum_ala['frames_decoded']} frames\n"
        f"FCS {sum_ala['fcs_ok']}/{sum_ala['fcs_bad']} ({sum_ala['fcs_per_pct']:.2f}% PER) | Drops: {sum_ala['blocks_dropped']}",
    ))
    fig, axes = plt.subplots(2, 2, figsize=(11.2, 6.8), dpi=160)
    for ax, (img_p, title, badge) in zip(axes.flat, cards):
        if img_p and Path(img_p).is_file():
            ax.imshow(Image.open(img_p))
        else:
            ax.text(0.5, 0.5, 'Frame unavailable', ha='center', va='center')
        ax.set_title(title, fontsize=10, fontweight='bold')
        ax.set_xticks([])
        ax.set_yticks([])
        ax.text(
            0.02, 0.04, badge, transform=ax.transAxes, fontsize=8.2, color='white',
            verticalalignment='bottom',
            bbox=dict(boxstyle='round,pad=0.35', facecolor='black', alpha=0.75, edgecolor='#555555'),
        )
    fig.suptitle('Hardware-Decoded 720p15 H.265 Video Over 920 MHz 2×2 Alamouti Conducted Link', fontsize=12, fontweight='bold')
    fig.tight_layout(h_pad=1.6)
    fig.savefig(assets_dir / 'fig2_10km_15km_video_proof.png')
    plt.close(fig)

    # Figure 3: 10 km & 15 km TX power budget chart (920 MHz & 2.45 GHz)
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(11.6, 5.0), sharey=True, dpi=160)
    ant_labels = ['2+6 dBi', '2+14 dBi', '6+14 dBi', '14+14 dBi']
    ant_prefixes = ('2+6 dBi', '2+14 dBi', '6+14 dBi', '14+14 dBi')

    def _lookup(freq_mhz, dist_km, mode_sub, ant_pref, margin=10.0):
        for r in power_rows:
            if (int(r['freq_mhz']) == freq_mhz and float(r['distance_km']) == dist_km
                    and float(r['fade_margin_db']) == margin and mode_sub in r['mode']
                    and r['antennas'].startswith(ant_pref)):
                return float(r['req_tx_total_dbm'])
        raise KeyError((freq_mhz, dist_km, mode_sub, ant_pref, margin))

    xs = np.arange(len(ant_labels))
    w = 0.2
    p1 = budget.P_TX_DBM
    p2 = budget.P_TX_DBM + 10.0 * math.log10(2.0)
    y_all = []
    for ax, f_mhz in ((ax1, 920), (ax2, 2450)):
        title = (f'{f_mhz / 1000.0:g} GHz' if f_mhz >= 1000 else f'{f_mhz} MHz') + \
            f' (FSPL {budget.fspl_db(f_mhz, 10.0):.1f} / {budget.fspl_db(f_mhz, 15.0):.1f} dB)'
        y_10_ala = [_lookup(f_mhz, 10.0, '2x independent', ap) for ap in ant_prefixes]
        y_15_ala = [_lookup(f_mhz, 15.0, '2x independent', ap) for ap in ant_prefixes]
        y_15_siso = [_lookup(f_mhz, 15.0, '1T1R SISO', ap) for ap in ant_prefixes]
        y_15_m15 = [_lookup(f_mhz, 15.0, '2x independent', ap, margin=15.0) for ap in ant_prefixes]
        y_all += y_10_ala + y_15_ala + y_15_siso + y_15_m15
        for off, ys, color, lab in (
            (-1.5, y_10_ala, '#2AA16E', '10 km, 2T2R (10 dB margin)'),
            (-0.5, y_15_ala, '#4852BA', '15 km, 2T2R (10 dB margin)'),
            (0.5, y_15_siso, '#C27C1B', '15 km, 1T1R SISO (10 dB margin)'),
            (1.5, y_15_m15, '#901E66', '15 km, 2T2R (15 dB margin)'),
        ):
            bars = ax.bar(xs + off * w, ys, width=w, color=color, label=lab)
            ax.bar_label(bars, fmt='%.1f', fontsize=5.8, padding=1.5)
        ax.axhline(p1, color='#2AA16E', ls='--', lw=1.2, label=f'PlutoSky nominal 1x PA (+{p1:.1f} dBm)' if ax is ax1 else None)
        ax.axhline(p2, color='#1b7837', ls=':', lw=1.3, label=f'PlutoSky nominal 2x PA (+{p2:.1f} dBm)' if ax is ax1 else None)
        ax.axhline(27.0, color='#901E66', ls='-.', lw=1.1, label='0.5 W PA (+27 dBm)' if ax is ax1 else None)
        ax.axhline(33.0, color='#7f0000', ls='--', lw=1.0, label='2.0 W PA (+33 dBm)' if ax is ax1 else None)
        ax.set_xticks(xs)
        ax.set_xticklabels(ant_labels, fontsize=9)
        ax.set_title(title)
        ax.set_xlabel('Antenna gains (TX + RX, 2 dB cable loss)')
        ax.grid(True, axis='y', alpha=0.3)
    ax1.set_ylabel('Required total TX power (dBm)')
    ax1.set_ylim(min(-4.0, min(y_all) - 3.0), max(42.0, max(y_all) + 4.0))
    ax1.legend(loc='upper right', fontsize=7.5)
    fig.suptitle('Required Total TX Power for 10 km & 15 km 720p15 Video (2.5 MSPS BPSK 1/2)', fontsize=11.5, fontweight='bold')
    fig.tight_layout()
    fig.savefig(assets_dir / 'fig3_power_budget_10km_15km.png')
    plt.close(fig)

    # Figure 4: 4-panel High TX-RX Difference Summary
    agc_rows = list(csv.DictReader((outdir / 'agc_flight_ramp.csv').open()))
    fig, ((a1, a2), (a3, a4)) = plt.subplots(2, 2, figsize=(11.2, 7.2), dpi=160)

    imb112 = {r['label'][len('imb_'):]: r for r in meas_rows if r['label'].startswith('imb_')}
    imb106 = {r['label'][len('imb106_'):]: r for r in meas_rows if r['label'].startswith('imb106_')}
    lbls = [k for k in imb112 if k in imb106]
    if lbls:
        x = np.arange(len(lbls))
        a1.bar(x - 0.19, [imb106[k]['fcs_per_pct'] for k in lbls], width=0.38, color='#2AA16E', label='Ch0 @ 106 dB (margin)')
        a1.bar(x + 0.19, [imb112[k]['fcs_per_pct'] for k in lbls], width=0.38, color='#C27C1B', label='Ch0 @ 112 dB (edge)')
        a1.set_xticks(x)
        a1.set_xticklabels(lbls, rotation=22, ha='right', fontsize=8)
        a1.set_ylabel('FCS PER (%)')
        a1.set_title('(A) High TX/RX Branch Imbalance (Path 2 weakened)')
        a1.legend(loc='upper left', fontsize=8)
        a1.grid(True, axis='y', alpha=0.28)

    cfo = sorted([r for r in meas_rows if r['label'].startswith('cfo_')], key=lambda r: r['rx_freq_offset_hz'])
    if cfo:
        offs_khz = [r['rx_freq_offset_hz'] / 1000.0 for r in cfo]
        pers = [r['fcs_per_pct'] for r in cfo]
        a2.plot(offs_khz, pers, 'o-', color='#4852BA', lw=1.8,
                label=f'Measured PER (max {max(pers):.2f}% across {min(offs_khz):+.0f}..{max(offs_khz):+.0f} kHz)')
        a2.axvline(0.092, color='#901E66', ls='--', lw=1.2, label='30 m/s UAV Doppler @ 920 MHz (92 Hz)')
        a2.set_xlabel('RX LO offset vs TX (kHz)')
        a2.set_ylabel('FCS PER (%)')
        a2.set_ylim(-0.5, 5.0)
        a2.set_title('(B) High TX-RX LO Frequency Offset Tolerance')
        a2.legend(loc='upper right', fontsize=8)
        a2.grid(True, alpha=0.28)

    if agc_rows:
        agc_sum = json.loads((outdir / 'agc_flight_ramp_summary.json').read_text())
        ta = [float(r['t_s']) for r in agc_rows]
        for key, ls, col, lab in (('rx0_hw_gain_db', '-', '#4852BA', 'AGC RX0 gain (dB)'),
                                  ('rx1_hw_gain_db', '--', '#2AA16E', 'AGC RX1 gain (dB)')):
            pts = [(t, float(r[key])) for t, r in zip(ta, agc_rows) if r[key] not in ('', None)]
            if pts:
                a3.plot(*zip(*pts), ls, color=col, lw=1.8, label=lab)
        losses = [float(r['equiv_loss_db']) for r in agc_rows]
        a3_r = a3.twinx()
        a3_r.plot(ta, losses, ':', color='#901E66', lw=1.8, label=f'Path loss ({min(losses):.0f} -> {max(losses):.0f} dB)')
        a3_r.set_ylabel('Equiv. path loss (dB)', color='#901E66')
        a3.set_xlabel('Elapsed stream time (s)')
        a3.set_ylabel('AD9361 slow_attack gain (dB)')
        a3.set_title(f'(C) Live Near-Far Flight Ramp ({max(losses) - min(losses):.0f} dB swing, '
                     f"{agc_sum['blocks_dropped']} drops, {agc_sum['fcs_per_pct']:.2f}% PER)")
        h1, l1 = a3.get_legend_handles_labels()
        h2, l2 = a3_r.get_legend_handles_labels()
        a3.legend(h1 + h2, l1 + l2, loc='upper left', fontsize=7.8)
        a3.grid(True, alpha=0.28)

    for h_km, col, ls in ((10.0, '#4852BA', '-'), (15.0, '#2AA16E', '--')):
        pts = [r for r in alt_rows if int(r['freq_mhz']) == 920 and float(r['horiz_km']) == h_km]
        a4.plot([float(r['delta_h_m']) for r in pts], [float(r['elev_deg']) for r in pts],
                marker='o', ls=ls, color=col, lw=1.8, label=f'{h_km:.0f} km horizontal')
    a4.axhline(10.0, color='#901E66', ls=':', lw=1.2, label='~10 deg high-gain omni half-beamwidth')
    a4.set_xlabel('UAV altitude above ground RX (m)')
    a4.set_ylabel('Elevation angle (deg)')
    a4.set_title('(D) Altitude Difference vs Elevation & Beamwidth')
    a4.legend(loc='upper left', fontsize=8)
    a4.grid(True, alpha=0.28)

    fig.suptitle('High TX–RX Differences: Branch Loss, LO Offset, Near–Far AGC, and Altitude', fontsize=11.8, fontweight='bold')
    fig.tight_layout()
    fig.savefig(assets_dir / 'fig4_high_tx_rx_diff.png')
    plt.close(fig)

    for name in PUBLISHED_DATA_FILES:
        shutil.copy2(outdir / name, assets_dir / name)
    live = {
        'fade_duel_alamouti': sum_ala,
        'fade_duel_siso': sum_siso,
        'fade_windows': {f'{m}_{k}': v for (m, k), v in win.items()},
        'agc_flight_ramp': json.loads((outdir / 'agc_flight_ramp_summary.json').read_text()),
        'distance_proofs': dist_proofs,
    }
    (assets_dir / 'live_proofs_summary.json').write_text(json.dumps(_strip_host_paths(live), indent=2) + '\n')
    print(f'Generated 4 tracked proof figures and {len(PUBLISHED_DATA_FILES) + 1} data files in {assets_dir}')


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--out-dir', type=Path, default=DEFAULT_OUT_DIR)
    ap.add_argument('--assets-dir', type=Path, default=DEFAULT_ASSETS_DIR)
    ap.add_argument('--idle-cal', action='store_true')
    ap.add_argument('--run-alamouti-suite', action='store_true')
    ap.add_argument('--run-siso-suite', action='store_true')
    ap.add_argument('--run-alamouti-proofs', action='store_true',
                    help='Run 45s Alamouti fade duel, 32s AGC ramp, and 3x 30s 10/15 km proofs')
    ap.add_argument('--run-siso-fade-duel', action='store_true',
                    help='Run 45s SISO fade duel (requires ofdm_trx_siso on TX)')
    ap.add_argument('--analyze', action='store_true')
    ap.add_argument('--make-proof-assets', action='store_true')
    ap.add_argument('--rx-gain', type=float, default=71.0)
    args = ap.parse_args()

    if (args.idle_cal or args.run_alamouti_suite or args.run_siso_suite
            or args.run_alamouti_proofs or args.run_siso_fade_duel):
        sess = BenchSession()
        try:
            sess.prepare_base_radio()
            if args.idle_cal:
                idle_rows = sess.measure_idle_noise([55.0, 60.0, 65.0, 68.0, 71.0, 73.0])
                args.out_dir.mkdir(parents=True, exist_ok=True)
                (args.out_dir / 'idle_noise_920mhz.json').write_text(json.dumps(idle_rows, indent=2) + '\n')
                for rg in (55.0, 71.0):
                    r = sess.run_point(
                        label=f'cal_gain_{int(rg)}', mode='alamouti',
                        equiv_loss0_db=112.0, equiv_loss1_db=112.0, rx_gain_db=rg, duration_s=10.0,
                    )
                    _append_jsonl_and_csv(args.out_dir, r)

            if args.run_alamouti_suite:
                # 2a) Per-PA full power sweep at optimal RX gain + 55 dB anchors
                for loss in (100.0, 108.0, 112.0):
                    _append_jsonl_and_csv(args.out_dir, sess.run_point(
                        label=f'sweep_55_{int(loss)}', mode='alamouti',
                        equiv_loss0_db=loss, equiv_loss1_db=loss, rx_gain_db=55.0, duration_s=10.0,
                    ))
                for loss in (100.0, 108.0, 112.0, 115.0, 118.0, 120.0, 121.0, 122.0, 123.0, 125.0):
                    r = sess.run_point(
                        label=f'sweep_opt_{loss:g}', mode='alamouti',
                        equiv_loss0_db=loss, equiv_loss1_db=loss, rx_gain_db=args.rx_gain, duration_s=10.0,
                    )
                    _append_jsonl_and_csv(args.out_dir, r)
                    if r['fcs_per_pct'] >= 95.0 and loss >= 121.0:
                        break

                # 2b) Matched total power (-3.01 dB per branch -> gain=724/1024)
                for loss in (108.0, 112.0, 114.0, 115.0, 116.0, 117.0, 118.0, 120.0):
                    r = sess.run_point(
                        label=f'sweep_eq_{loss:g}', mode='alamouti',
                        equiv_loss0_db=loss, equiv_loss1_db=loss,
                        rx_gain_db=args.rx_gain, extra_digital_db=3.01, duration_s=10.0,
                    )
                    _append_jsonl_and_csv(args.out_dir, r)
                    if r['fcs_per_pct'] >= 95.0 and loss >= 116.0:
                        break

                # 3) High branch difference (Ch0 at 112 dB = 10 km FSPL, Ch1 weakened by Delta)
                for tag, l1 in (('d0', 112.0), ('d10', 122.0), ('d20', 132.0), ('d30', 142.0), ('tx1_only', None)):
                    _append_jsonl_and_csv(args.out_dir, sess.run_point(
                        label=f'imb_{tag}', mode='alamouti',
                        equiv_loss0_db=112.0, equiv_loss1_db=l1,
                        rx_gain_db=args.rx_gain, duration_s=10.0,
                    ))
                _append_jsonl_and_csv(args.out_dir, sess.run_point(
                    label='imb_tx2_only', mode='alamouti',
                    equiv_loss0_db=None, equiv_loss1_db=112.0,
                    rx_gain_db=args.rx_gain, duration_s=10.0,
                ))

                # Near-far dynamic range with slow_attack AGC
                for tag, loss in (('near_85', 85.0), ('far_115', 115.0)):
                    _append_jsonl_and_csv(args.out_dir, sess.run_point(
                        label=f'agc_{tag}', mode='alamouti',
                        equiv_loss0_db=loss, equiv_loss1_db=loss,
                        rx_gain_db=55.0, gain_mode='slow_attack', duration_s=10.0,
                    ))

                # 4) High TX-RX LO frequency offset tolerance (at 105 dB)
                for off_hz in (0.0, 5000.0, 10000.0, 15000.0, 20000.0, -15000.0):
                    _append_jsonl_and_csv(args.out_dir, sess.run_point(
                        label=f'cfo_{int(off_hz)}', mode='alamouti',
                        equiv_loss0_db=105.0, equiv_loss1_db=105.0,
                        rx_gain_db=args.rx_gain, rx_freq_offset_hz=off_hz, duration_s=10.0,
                    ))

                # 2d) 30 s sustained proofs at 10 km (112 dB) and 15 km (115 dB) equiv loss
                for tag, loss in (('sustained_10km_112db', 112.0), ('sustained_15km_115db', 115.0)):
                    _append_jsonl_and_csv(args.out_dir, sess.run_point(
                        label=tag, mode='alamouti',
                        equiv_loss0_db=loss, equiv_loss1_db=loss,
                        rx_gain_db=args.rx_gain, duration_s=30.0,
                    ))

            if args.run_siso_suite:
                for loss in (100.0, 106.0, 110.0):
                    _append_jsonl_and_csv(args.out_dir, sess.run_point(
                        label=f'sweep_55_{int(loss)}', mode='siso',
                        equiv_loss0_db=loss, equiv_loss1_db=None, rx_gain_db=55.0, duration_s=10.0,
                    ))
                for loss in (100.0, 106.0, 110.0, 112.0, 114.0, 115.0, 116.0, 117.0, 118.0, 120.0):
                    r = sess.run_point(
                        label=f'sweep_opt_{loss:g}', mode='siso',
                        equiv_loss0_db=loss, equiv_loss1_db=None, rx_gain_db=args.rx_gain, duration_s=10.0,
                    )
                    _append_jsonl_and_csv(args.out_dir, r)
                    if r['fcs_per_pct'] >= 95.0 and loss >= 114.0:
                        break

            if args.run_alamouti_proofs:
                run_live_fade_duel(sess, 'alamouti', args.out_dir, duration_s=45.0)
                run_live_agc_flight_ramp(sess, args.out_dir, duration_s=32.0)
                run_real_distance_proofs(sess, args.out_dir)

            if args.run_siso_fade_duel:
                run_live_fade_duel(sess, 'siso', args.out_dir, duration_s=45.0)
        finally:
            sess.close()

    if args.analyze:
        analyze_and_plot(args.out_dir)
    if args.make_proof_assets:
        make_proof_assets(args.out_dir, args.assets_dir)

    return 0


if __name__ == '__main__':
    raise SystemExit(main())
