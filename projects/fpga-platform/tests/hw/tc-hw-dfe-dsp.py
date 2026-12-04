#!/usr/bin/env python3
"""Live hardware A/B DSP check for user_slot_dfe_rf on AD9361 digital loopback.

Tests on live hardware (@0x43C0_0000):
  1. Bypass baseline (CTRL=0x83): injected TX DC (+600, -450) + tone passes un-altered.
  2. RX DC blocker (CTRL=0x66, shift=6): residual RX DC collapses near 0 LSB while
     RX_DC_EST (0x30) tracks the injected (+600, -450) DC offset.
  3. TX symmetric clipper (CTRL=0x89, TX_CLIP_THRESH=0x2000): captured RX peak clamps
     at +/-512 (0x2000 >> 4) and TX_CLIP_CNT (0x2C) increments.
"""
import argparse
import gc
import json
import os
import stat
import subprocess
import tempfile
import time
from pathlib import Path

import numpy as np
from gnuradio import blocks, gr, iio

BASE = 0x43C00000


def ensure_askpass(password):
    """Prepare non-interactive SSH_ASKPASS environment."""
    env = os.environ.copy()
    if env.get('SSH_ASKPASS'):
        env.setdefault('SSH_ASKPASS_REQUIRE', 'force')
        env.setdefault('DISPLAY', ':0')
        return env, None
    fd, path = tempfile.mkstemp(prefix='fpga_ask_')
    with os.fdopen(fd, 'w') as fh:
        fh.write(f'#!/bin/sh\necho {password}\n')
    os.chmod(path, stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
    env['SSH_ASKPASS'] = path
    env['SSH_ASKPASS_REQUIRE'] = 'force'
    env.setdefault('DISPLAY', ':0')
    return env, path


def bsh(ip, user, env, cmd):
    """Execute *cmd* over SSH and return stripped stdout."""
    res = subprocess.run(
        [
            'ssh',
            '-o', 'StrictHostKeyChecking=no',
            '-o', 'UserKnownHostsFile=/dev/null',
            '-o', 'ConnectTimeout=5',
            '-o', 'LogLevel=ERROR',
            '-o', 'PreferredAuthentications=password',
            '-o', 'PubkeyAuthentication=no',
            f'{user}@{ip}',
            cmd,
        ],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def devmem_r(ip, user, env, offset):
    """Read a 32-bit CSR register at BASE + offset."""
    return int(bsh(ip, user, env, f'devmem 0x{BASE + offset:08X}'), 16)


def devmem_w(ip, user, env, offset, val):
    """Write a 32-bit CSR register at BASE + offset."""
    bsh(ip, user, env, f'devmem 0x{BASE + offset:08X} 32 0x{val:08X}')


def capture_rx(ip, num_samples=65536, discard=8192):
    """Capture 12-bit sign-extended int16 I/Q samples via iio_readdev."""
    raw = subprocess.check_output(
        [
            'iio_readdev',
            '-u', f'ip:{ip}',
            '-b', '16384',
            '-s', str(num_samples),
            'cf-ad9361-lpc',
            'voltage0',
            'voltage1',
        ]
    )
    arr = np.frombuffer(raw, dtype='<i2').reshape(-1, 2)
    return arr[discard:]


def s16(val):
    """Convert unsigned 16-bit integer to signed Python int."""
    val &= 0xFFFF
    return val - 0x10000 if val & 0x8000 else val


def _aligned_phase_rms_deg(rx_iq, tx_z):
    """Circularly align *rx_iq* against *tx_z* and return RMS phase distortion in degrees."""
    n_len = len(tx_z)
    seg = rx_iq[:n_len, 0].astype(np.float64) + 1j * rx_iq[:n_len, 1].astype(np.float64)
    u_rx = seg / np.maximum(np.abs(seg), 1.0)
    u_tx = tx_z / np.maximum(np.abs(tx_z), 1.0)
    xc = np.real(np.fft.ifft(np.fft.fft(u_rx) * np.conj(np.fft.fft(u_tx))))
    k_peak = int(np.argmax(xc))
    best_s = 0
    best_corr = -1e18
    for base in (k_peak, (n_len - k_peak) % n_len):
        for d in (-1, 0, 1):
            s = (base + d) % n_len
            c = float(np.real(np.vdot(np.roll(u_tx, s), u_rx)))
            if c > best_corr:
                best_corr = c
                best_s = s
    tx_al = np.roll(tx_z, best_s)
    mask = np.abs(tx_al) >= 256.0
    ph_err = np.angle(seg[mask] * np.conj(tx_al[mask]))
    return float(np.degrees(np.sqrt(np.mean(ph_err ** 2))))


def run_test(ip, user, password, sample_rate, freq_hz, dc_i, dc_q, clip_thresh_12b):
    """Run live A/B DSP checks and return structured result dict."""
    env, tmp_ask = ensure_askpass(password)
    phy_dev = None
    orig_rate = None
    tb = None
    try:
        phy_dev = bsh(
            ip, user, env,
            "for d in /sys/bus/iio/devices/iio:device*; do "
            "[ \"$(cat $d/name 2>/dev/null)\" = ad9361-phy ] && basename $d && break; done",
        )
        orig_rate = bsh(ip, user, env, f'cat /sys/bus/iio/devices/{phy_dev}/in_voltage_sampling_frequency')

        buf_len = 4096
        n = np.arange(buf_len, dtype=np.float64)
        # Tone (~200 kHz exact cycles in 4096 @ 4 MSPS) + DC offset in 12-bit integer units
        cycles = round(200_000 * buf_len / sample_rate)
        tone = 800.0 * np.exp(1j * 2.0 * np.pi * cycles * n / buf_len)
        iq12_i = np.clip(np.round(dc_i + tone.real), -2047, 2047).astype(np.int16)
        iq12_q = np.clip(np.round(dc_q + tone.imag), -2047, 2047).astype(np.int16)
        tx_c = ((iq12_i + 1j * iq12_q) / 2048.0).astype(np.complex64)

        bsh(ip, user, env, f'echo 1 > /sys/kernel/debug/iio/{phy_dev}/loopback')
        devmem_w(ip, user, env, 0x0C, 0x00000083) # safe bypass baseline

        tb = gr.top_block()
        src = blocks.vector_source_c(tx_c.tolist(), True)
        sink = iio.fmcomms2_sink_fc32(f'ip:{ip}', [True, True], buf_len * 2, True)
        sink.set_samplerate(int(sample_rate))
        sink.set_bandwidth(int(sample_rate * 0.8))
        sink.set_frequency(int(freq_hz))
        sink.set_attenuation(0, 10.0)
        sink.set_filter_params('Auto', '', 0, 0)
        tb.connect(src, sink)
        tb.start()
        time.sleep(0.35)

        # 1) Bypass baseline
        devmem_w(ip, user, env, 0x18, 0x1)
        time.sleep(0.15)
        rx_byp = capture_rx(ip)
        rx_peak_byp = devmem_r(ip, user, env, 0x20)
        bypass_res = {
            'ctrl': '0x00000083',
            'mean_i': round(float(np.mean(rx_byp[:, 0])), 3),
            'mean_q': round(float(np.mean(rx_byp[:, 1])), 3),
            'max_abs_i': int(np.max(np.abs(rx_byp[:, 0]))),
            'max_abs_q': int(np.max(np.abs(rx_byp[:, 1]))),
            'csr_rx_peak_i': rx_peak_byp & 0xFFFF,
            'csr_rx_peak_q': (rx_peak_byp >> 16) & 0xFFFF,
        }

        # 2) RX DC blocker ON (RX_BYPASS=0, TX_BYPASS=1, RX_DC_EN=1, shift=8 -> 0x86)
        devmem_w(ip, user, env, 0x0C, 0x00000086)
        time.sleep(0.45)
        devmem_w(ip, user, env, 0x18, 0x1)
        time.sleep(0.15)
        rx_dc = capture_rx(ip)
        dc_est_raw = devmem_r(ip, user, env, 0x30)
        rx_pwr_byp_on = devmem_r(ip, user, env, 0x3C)
        dc_est_i = s16(dc_est_raw & 0xFFFF)
        dc_est_q = s16((dc_est_raw >> 16) & 0xFFFF)
        dc_res = {
            'ctrl': '0x00000086',
            'mean_i': round(float(np.mean(rx_dc[:, 0])), 3),
            'mean_q': round(float(np.mean(rx_dc[:, 1])), 3),
            'csr_dc_est_i': dc_est_i,
            'csr_dc_est_q': dc_est_q,
            'csr_rx_pwr_avg': int(rx_pwr_byp_on),
        }

        # 3) TX symmetric clipper ON (RX_BYPASS=1, TX_BYPASS=0, TX_CLIP_EN=1 -> 0x89)
        tx_thresh_16b = clip_thresh_12b << 4
        devmem_w(ip, user, env, 0x10, tx_thresh_16b)
        devmem_w(ip, user, env, 0x0C, 0x00000089)
        time.sleep(0.20)
        devmem_w(ip, user, env, 0x18, 0x1)
        time.sleep(0.15)
        rx_clip = capture_rx(ip)
        tx_clip_cnt = devmem_r(ip, user, env, 0x2C)
        tx_peak_raw = devmem_r(ip, user, env, 0x28)
        tx_z = iq12_i.astype(np.float64) + 1j * iq12_q.astype(np.float64)
        clip_ph_rms_deg = _aligned_phase_rms_deg(rx_clip, tx_z)
        clip_res = {
            'ctrl': '0x00000089',
            'tx_clip_thresh_hex': f'0x{tx_thresh_16b:08X}',
            'expected_12b_ceiling': int(clip_thresh_12b),
            'rx_max_abs_i': int(np.max(np.abs(rx_clip[:, 0]))),
            'rx_max_abs_q': int(np.max(np.abs(rx_clip[:, 1]))),
            'phase_rms_deg': round(clip_ph_rms_deg, 3),
            'csr_tx_clip_cnt': int(tx_clip_cnt),
            'csr_tx_peak_i': tx_peak_raw & 0xFFFF,
            'csr_tx_peak_q': (tx_peak_raw >> 16) & 0xFFFF,
        }

        # 4) TX Polar Vector CFR ON (CTRL=0x289, thresh=512 -> 0x2000)
        # Check circular magnitude clamp & low instantaneous phase distortion vs aligned TX
        devmem_w(ip, user, env, 0x10, tx_thresh_16b)
        devmem_w(ip, user, env, 0x0C, 0x00000289)
        time.sleep(0.20)
        devmem_w(ip, user, env, 0x18, 0x1)
        time.sleep(0.15)
        rx_cfr = capture_rx(ip)
        cfr_mag = np.hypot(rx_cfr[:, 0].astype(np.float64), rx_cfr[:, 1].astype(np.float64))
        cfr_clip_cnt = devmem_r(ip, user, env, 0x2C)
        tx_pwr_cfr = devmem_r(ip, user, env, 0x40)
        cfr_ph_rms_deg = _aligned_phase_rms_deg(rx_cfr, tx_z)
        cfr_res = {
            'ctrl': '0x00000289',
            'rx_mag_max': round(float(np.max(cfr_mag)), 2),
            'expected_12b_ceiling': int(clip_thresh_12b),
            'phase_rms_deg': round(cfr_ph_rms_deg, 3),
            'csr_tx_clip_cnt': int(cfr_clip_cnt),
            'csr_tx_pwr_avg': int(tx_pwr_cfr),
        }

        # 5) TX Smooth Burst Ramp (CTRL=0xC81 mute -> CTRL=0x481 unmute)
        devmem_w(ip, user, env, 0x4C, 0x00000100)
        devmem_w(ip, user, env, 0x0C, 0x00000C81)
        time.sleep(0.15)
        rx_muted = capture_rx(ip)
        muted_max = int(np.max(np.abs(rx_muted)))
        devmem_w(ip, user, env, 0x0C, 0x00000481)
        time.sleep(0.15)
        rx_unmuted = capture_rx(ip)
        unmuted_max = int(np.max(np.abs(rx_unmuted)))
        ramp_res = {
            'muted_max_abs': muted_max,
            'unmuted_max_abs': unmuted_max,
        }

        # 6) RX 2x2 IQ Imbalance Compensator (inject imbalanced tone, apply inverse Q2.14)
        tb.stop()
        tb.wait()
        tb.disconnect_all()
        del src, sink, tb
        tb = None
        gc.collect()
        time.sleep(0.4)
        phi = np.radians(7.0)
        iq_imb = 1.15 * 800.0 * np.cos(2.0 * np.pi * cycles * n / buf_len) + \
                 1j * (0.88 * 800.0 * np.sin(2.0 * np.pi * cycles * n / buf_len + phi))
        tx_imb_c = (iq_imb / 2048.0).astype(np.complex64)
        tb = gr.top_block()
        src2 = blocks.vector_source_c(tx_imb_c.tolist(), True)
        sink2 = iio.fmcomms2_sink_fc32(f'ip:{ip}', [True, True], buf_len * 2, True)
        sink2.set_samplerate(int(sample_rate))
        sink2.set_bandwidth(int(sample_rate * 0.8))
        sink2.set_frequency(int(freq_hz))
        sink2.set_attenuation(0, 10.0)
        sink2.set_filter_params('Auto', '', 0, 0)
        tb.connect(src2, sink2)
        devmem_w(ip, user, env, 0x0C, 0x00000083)
        tb.start()
        time.sleep(0.35)

        def measure_irr(ctrl_val):
            devmem_w(ip, user, env, 0x0C, ctrl_val)
            time.sleep(0.15)
            cap = capture_rx(ip)[:4096]
            z = cap[:, 0].astype(np.float64) + 1j * cap[:, 1].astype(np.float64)
            sp = np.abs(np.fft.fft(z * np.hanning(len(z)))) ** 2
            p_sig = float(np.max(sp[1:len(z) // 2]))
            k_sig = int(np.argmax(sp[1:len(z) // 2]) + 1)
            k_img = len(z) - k_sig
            p_img = float(np.max(sp[max(1, k_img - 2):min(len(z), k_img + 3)]))
            return 10.0 * np.log10(p_sig / max(p_img, 1e-12))

        irr_off = measure_irr(0x00000083)
        inv_gi = int(round(16384.0 / 1.15)) & 0xFFFF
        inv_gq = int(round(16384.0 / (0.88 * np.cos(phi)))) & 0xFFFF
        inv_pc = int(round(-16384.0 * np.tan(phi) / 1.15)) & 0xFFFF
        devmem_w(ip, user, env, 0x44, (inv_pc << 16) | inv_gi)
        devmem_w(ip, user, env, 0x48, inv_gq)
        irr_on = measure_irr(0x00000182)
        iq_res = {
            'irr_off_db': round(float(irr_off), 2),
            'irr_on_db': round(float(irr_on), 2),
            'irr_gain_db': round(float(irr_on - irr_off), 2),
        }

        passed = (
            abs(bypass_res['mean_i'] - dc_i) < 20.0
            and abs(bypass_res['mean_q'] - dc_q) < 20.0
            and abs(dc_res['mean_i']) < 10.0
            and abs(dc_res['mean_q']) < 10.0
            and abs(dc_est_i - dc_i) <= 15
            and abs(dc_est_q - dc_q) <= 15
            and clip_res['rx_max_abs_i'] <= clip_thresh_12b
            and clip_res['rx_max_abs_q'] <= clip_thresh_12b
            and clip_res['csr_tx_clip_cnt'] > 0
            and cfr_res['rx_mag_max'] <= clip_thresh_12b * 1.04
            and cfr_res['phase_rms_deg'] < 0.8
            and cfr_res['phase_rms_deg'] < clip_res['phase_rms_deg'] * 0.25
            and ramp_res['muted_max_abs'] <= 2
            and ramp_res['unmuted_max_abs'] >= 500
            and iq_res['irr_gain_db'] >= 20.0
        )

        return {
            'board_ip': ip,
            'injected_dc_i': dc_i,
            'injected_dc_q': dc_q,
            'bypass': bypass_res,
            'rx_dc_blocker': dc_res,
            'tx_clipper': clip_res,
            'tx_polar_cfr': cfr_res,
            'tx_burst_ramp': ramp_res,
            'rx_iq_comp': iq_res,
            'passed': bool(passed),
        }
    finally:
        if tb is not None:
            try:
                tb.stop()
                tb.wait()
            except Exception:
                pass
        try:
            devmem_w(ip, user, env, 0x0C, 0x00000083)
            devmem_w(ip, user, env, 0x10, 0x00007FF0)
        except Exception:
            pass
        if phy_dev:
            try:
                bsh(ip, user, env, f'echo 0 > /sys/kernel/debug/iio/{phy_dev}/loopback')
            except Exception:
                pass
            if orig_rate:
                try:
                    bsh(ip, user, env, f'echo {orig_rate} > /sys/bus/iio/devices/{phy_dev}/in_voltage_sampling_frequency')
                except Exception:
                    pass
        if tmp_ask and os.path.exists(tmp_ask):
            os.unlink(tmp_ask)


def main():
    ap = argparse.ArgumentParser(description='Live A/B hardware check for dfe_rf DSP slot.')
    ap.add_argument('--board-ip', required=True)
    ap.add_argument('--user', default=os.environ.get('BOARD_USER', 'root'))
    ap.add_argument('--password', default=os.environ.get('BOARD_PASS', 'analog'))
    ap.add_argument('--sample-rate', type=int, default=4_000_000)
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--dc-i', type=int, default=600)
    ap.add_argument('--dc-q', type=int, default=-450)
    ap.add_argument('--clip-thresh-12b', type=int, default=512)
    ap.add_argument('--output', default=None)
    args = ap.parse_args()

    res = run_test(
        args.board_ip,
        args.user,
        args.password,
        args.sample_rate,
        args.freq,
        args.dc_i,
        args.dc_q,
        args.clip_thresh_12b,
    )
    text = json.dumps(res, indent=2) + '\n'
    if args.output:
        p = Path(args.output)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    print(text, end='')
    raise SystemExit(0 if res['passed'] else 1)


if __name__ == '__main__':
    main()
