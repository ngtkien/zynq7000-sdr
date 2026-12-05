#!/usr/bin/env python3
"""Closed-loop blind RX I/Q imbalance calibrator for PlutoSky dfe_iq_comp.v.

Targets AXI4-Lite CSRs on base 0x43C00000 (shared by dfe_rf and ofdm_phy):
  - 0x0C CTRL           : bit 0 RX_BYPASS, bit 2 RX_DC_EN, bit 8 RX_IQ_EN
  - 0x44 RX_IQ_GAIN_PHS : [31:16] = phase_c (Q2.14), [15:0] = gain_i (Q2.14)
  - 0x48 RX_IQ_GAIN_Q   : [15:0]  = gain_q (Q2.14)

Modes:
  --selftest        Deterministic offline validation of the blind Q2.14 solver,
                    bit-exact dfe_iq_comp.v model, IRR gain (>=35 dB, >60 dB
                    post-cal), and 64-FFT OFDM EVM (<-40 dB).
  --board-ip <ip>   Live AD9361 internal-loopback calibration over SSH/IIO
                    (supports --dry-run to solve without writing CSRs).
"""
import argparse
import gc
import json
import math
import os
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

BASE_ADDR = 0x43C00000
CSR_CTRL = 0x0C
CSR_STAT_CTRL = 0x18
CSR_RX_IQ_GAIN_PHS = 0x44
CSR_RX_IQ_GAIN_Q = 0x48
Q14_ONE = 16384


def to_s16(val):
    """Interpret the low 16 bits of *val* as a signed 16-bit integer."""
    v = int(val) & 0xFFFF
    return v - 0x10000 if (v & 0x8000) else v


def sat12(arr):
    """Saturate integer array to signed 12-bit range [-2048, 2047]."""
    return np.clip(arr, -2048, 2047).astype(np.int64)


def dfe_iq_comp_q14(in_i, in_q, gain_i_q14, gain_q_q14, phase_c_q14):
    """Bit-exact fixed-point model of dfe_iq_comp.v (Q2.14, 12-bit signed I/Q).

    Matches RTL:
      I_out = sat12((in_i12 * gain_i + 8192) >>> 14)
      Q_out = sat12((in_i12 * phase_c + in_q12 * gain_q + 8192) >>> 14)
    """
    i12 = sat12(np.round(in_i).astype(np.int64))
    q12 = sat12(np.round(in_q).astype(np.int64))
    gi = int(to_s16(gain_i_q14))
    gq = int(to_s16(gain_q_q14))
    pc = int(to_s16(phase_c_q14))

    sum_i = i12 * gi + 8192
    sum_q = i12 * pc + q12 * gq + 8192
    out_i = sat12(sum_i >> 14)
    out_q = sat12(sum_q >> 14)
    return out_i, out_q


def pack_rx_iq_csrs(gain_i_q14, gain_q_q14, phase_c_q14):
    """Pack Q2.14 coefficients into 0x44 RX_IQ_GAIN_PHS and 0x48 RX_IQ_GAIN_Q."""
    gi = int(gain_i_q14) & 0xFFFF
    gq = int(gain_q_q14) & 0xFFFF
    pc = int(phase_c_q14) & 0xFFFF
    reg_0x44 = (pc << 16) | gi
    reg_0x48 = gq
    return reg_0x44, reg_0x48


def solve_iq_blind(iq_i, iq_q):
    """Blind second-order moment (Gram-Schmidt whitening) RX I/Q solver.

    Estimates DC-removed moments R_ii, R_qq, R_iq and computes the lower-
    triangular compensation matrix:
      [I_out]   [c_i  0 ] [I_in]
      [Q_out] = [c_p c_q] [Q_in]
    Normalized so max(c_i, c_q) == 1.0 (avoiding 12-bit saturation) while
    setting c_q = 1.0 whenever R_ii >= R_qq.
    """
    xi = np.asarray(iq_i, dtype=np.float64)
    xq = np.asarray(iq_q, dtype=np.float64)
    xi = xi - np.mean(xi)
    xq = xq - np.mean(xq)

    r_ii = float(np.mean(xi * xi))
    r_qq = float(np.mean(xq * xq))
    r_iq = float(np.mean(xi * xq))
    if r_ii <= 1e-12 or r_qq <= 1e-12:
        raise ValueError('Signal power too low to estimate I/Q imbalance')

    det = r_ii * r_qq - r_iq * r_iq
    if det <= 1e-12:
        raise ValueError('Degenerate capture (collinear I and Q channels)')

    sqrt_det = math.sqrt(det)
    c_i = sqrt_det / r_ii
    c_p = -r_iq / r_ii
    c_q = 1.0
    if c_i > 1.0:
        scale = 1.0 / c_i
        c_i = 1.0
        c_q = scale
        c_p = c_p * scale

    sin_phi = max(-0.999999, min(0.999999, r_iq / math.sqrt(r_ii * r_qq)))
    est_phase_deg = math.degrees(math.asin(sin_phi))
    est_gain_ratio = math.sqrt(r_ii / r_qq)

    return {
        'c_i': c_i,
        'c_q': c_q,
        'c_p': c_p,
        'gain_q14': quantize_q14(c_i),
        'gain_q_q14': quantize_q14(c_q),
        'phase_q14': quantize_q14(c_p),
        'est_gain_ratio': est_gain_ratio,
        'est_phase_deg': est_phase_deg,
    }


def quantize_q14(val):
    """Quantize float scalar to signed Q2.14 integer [-32768, 32767]."""
    return int(max(-32768, min(32767, round(val * Q14_ONE))))


def compose_q14_matrices(delta_solve, prev_solve):
    """Compose C_new = C_delta * C_prev for closed-loop refinement."""
    di, dq, dp = delta_solve['c_i'], delta_solve['c_q'], delta_solve['c_p']
    pi, pq, pp = prev_solve['c_i'], prev_solve['c_q'], prev_solve['c_p']
    c_i = di * pi
    c_p = dp * pi + dq * pp
    c_q = dq * pq
    peak = max(abs(c_i), abs(c_q), 1e-12)
    if peak != 1.0:
        c_i /= peak
        c_q /= peak
        c_p /= peak
    return {
        'c_i': c_i,
        'c_q': c_q,
        'c_p': c_p,
        'gain_q14': quantize_q14(c_i),
        'gain_q_q14': quantize_q14(c_q),
        'phase_q14': quantize_q14(c_p),
        'est_gain_ratio': delta_solve['est_gain_ratio'],
        'est_phase_deg': delta_solve['est_phase_deg'],
    }


def measure_tone_irr_db(iq_i, iq_q):
    """Measure Image Rejection Ratio (dB) on a complex single-tone capture."""
    xi = np.asarray(iq_i, dtype=np.float64)
    xq = np.asarray(iq_q, dtype=np.float64)
    z = (xi - np.mean(xi)) + 1j * (xq - np.mean(xq))
    win = np.hanning(len(z))
    spec = np.abs(np.fft.fft(z * win)) ** 2
    n = len(z)
    # Exclude DC neighborhood; search positive half for fundamental, mirror for image
    pos = spec[2:(n // 2) - 1]
    k_sig = int(np.argmax(pos)) + 2
    p_sig = float(np.sum(spec[max(1, k_sig - 2):min(n // 2, k_sig + 3)]))
    k_img = n - k_sig
    p_img = float(np.sum(spec[max(n // 2, k_img - 2):min(n, k_img + 3)]))
    if p_img <= 0.0:
        return 120.0
    return float(10.0 * math.log10(max(p_sig, 1e-15) / max(p_img, 1e-15)))


def _build_ofdm_test_burst(num_syms=32, seed=20261205):
    """Build deterministic 64-FFT 256-QAM OFDM burst (48 data + 4 pilots, 16 CP)."""
    rng = np.random.default_rng(seed)
    sc_data = np.array(
        list(range(-26, -21)) + list(range(-20, -7)) + list(range(-6, 0)) +
        list(range(1, 7)) + list(range(8, 21)) + list(range(22, 27)),
        dtype=np.int64,
    )
    sc_pilot = np.array([-21, -7, 7, 21], dtype=np.int64)
    idx_data = np.mod(sc_data, 64)
    idx_pilot = np.mod(sc_pilot, 64)
    levels = np.arange(-15, 16, 2, dtype=np.float64)

    tx_syms = []
    time_blocks = []
    for _ in range(num_syms):
        i_lvl = rng.choice(levels, size=48)
        q_lvl = rng.choice(levels, size=48)
        data_sc = (i_lvl + 1j * q_lvl) / math.sqrt(170.0)
        tx_syms.append(data_sc)
        freq = np.zeros(64, dtype=np.complex128)
        freq[idx_data] = data_sc
        freq[idx_pilot] = np.array([1.0, 1.0, 1.0, -1.0])
        td = np.fft.ifft(freq, 64)
        time_blocks.append(np.concatenate([td[48:64], td]))
    return np.concatenate(time_blocks), np.concatenate(tx_syms), idx_data, idx_pilot


def _measure_ofdm_evm_db(rx_i, rx_q, num_syms, idx_data, idx_pilot, tx_syms):
    """Demodulate CP-OFDM symbols, normalize common gain/phase via pilots, return EVM (dB)."""
    z = np.asarray(rx_i, dtype=np.float64) + 1j * np.asarray(rx_q, dtype=np.float64)
    rx_sc = []
    pilot_rx = []
    pilot_ref = np.array([1.0, 1.0, 1.0, -1.0], dtype=np.complex128)
    for s in range(num_syms):
        sym = z[s * 80 + 16:(s + 1) * 80]
        yf = np.fft.fft(sym, 64)
        rx_sc.append(yf[idx_data])
        pilot_rx.append(yf[idx_pilot])
    rx_all = np.concatenate(rx_sc)
    p_all = np.concatenate(pilot_rx)
    p_ref_all = np.tile(pilot_ref, num_syms)
    h_est = np.vdot(p_ref_all, p_all) / np.vdot(p_ref_all, p_ref_all)
    eq = rx_all / h_est
    err = np.mean(np.abs(eq - tx_syms) ** 2)
    ref = np.mean(np.abs(tx_syms) ** 2)
    return float(10.0 * math.log10(max(err, 1e-15) / max(ref, 1e-15)))


def _inject_rx_imbalance_12b(sig_c, gain_i, gain_q, phase_deg, dc_i=0.0, dc_q=0.0):
    """Apply analog RX gain/phase imbalance + DC offset and 12-bit ADC quantization."""
    phi = math.radians(phase_deg)
    i_val = dc_i + gain_i * sig_c.real
    q_val = dc_q + gain_q * (math.sin(phi) * sig_c.real + math.cos(phi) * sig_c.imag)
    return sat12(np.round(i_val)), sat12(np.round(q_val))


def run_selftest():
    """Run deterministic offline RX I/Q calibration + OFDM EVM verification."""
    inj_gain_i = 1.04
    inj_gain_q = 1.00
    inj_phase_deg = 3.5
    inj_dc_i = 120.0
    inj_dc_q = -85.0

    n_samp = 8192
    n = np.arange(n_samp, dtype=np.float64)
    tone = 900.0 * np.exp(1j * 2.0 * math.pi * 400.0 * n / n_samp)
    raw_i, raw_q = _inject_rx_imbalance_12b(
        tone, inj_gain_i, inj_gain_q, inj_phase_deg, inj_dc_i, inj_dc_q
    )

    # Strip DC (modeling settled dfe_dc_blocker upstream of dfe_iq_comp) for IRR baseline
    no_dc_i = sat12(np.round(raw_i - np.mean(raw_i)))
    no_dc_q = sat12(np.round(raw_q - np.mean(raw_q)))
    irr_before_db = measure_tone_irr_db(no_dc_i, no_dc_q)

    # Closed-loop blind solve (iteration 1 + 1 refinement pass)
    sol = solve_iq_blind(raw_i, raw_q)
    cal_i, cal_q = dfe_iq_comp_q14(
        no_dc_i, no_dc_q, sol['gain_q14'], sol['gain_q_q14'], sol['phase_q14']
    )
    irr_iter1_db = measure_tone_irr_db(cal_i, cal_q)

    if irr_iter1_db < 70.0:
        sol_delta = solve_iq_blind(cal_i, cal_q)
        sol_refined = compose_q14_matrices(sol_delta, sol)
        cal2_i, cal2_q = dfe_iq_comp_q14(
            no_dc_i, no_dc_q,
            sol_refined['gain_q14'], sol_refined['gain_q_q14'], sol_refined['phase_q14']
        )
        if measure_tone_irr_db(cal2_i, cal2_q) > irr_iter1_db:
            sol = sol_refined
            cal_i, cal_q = cal2_i, cal2_q

    irr_after_db = measure_tone_irr_db(cal_i, cal_q)
    irr_gain_db = irr_after_db - irr_before_db

    # Verify solved Q2.14 coefficients on a 64-FFT 256-QAM OFDM burst
    num_syms = 32
    ofdm_td, tx_syms, idx_data, idx_pilot = _build_ofdm_test_burst(num_syms=num_syms)
    rms_target = 380.0
    ofdm_scaled = ofdm_td * (rms_target / math.sqrt(float(np.mean(np.abs(ofdm_td) ** 2))))
    ofdm_raw_i, ofdm_raw_q = _inject_rx_imbalance_12b(
        ofdm_scaled, inj_gain_i, inj_gain_q, inj_phase_deg
    )
    evm_before_db = _measure_ofdm_evm_db(
        ofdm_raw_i, ofdm_raw_q, num_syms, idx_data, idx_pilot, tx_syms
    )
    ofdm_cal_i, ofdm_cal_q = dfe_iq_comp_q14(
        ofdm_raw_i, ofdm_raw_q, sol['gain_q14'], sol['gain_q_q14'], sol['phase_q14']
    )
    evm_after_db = _measure_ofdm_evm_db(
        ofdm_cal_i, ofdm_cal_q, num_syms, idx_data, idx_pilot, tx_syms
    )

    reg_0x44, reg_0x48 = pack_rx_iq_csrs(
        sol['gain_q14'], sol['gain_q_q14'], sol['phase_q14']
    )
    passed = (
        irr_gain_db >= 35.0
        and irr_after_db > 60.0
        and evm_after_db < -40.0
    )

    res = {
        'mode': 'selftest',
        'injected': {
            'gain_i': inj_gain_i,
            'gain_q': inj_gain_q,
            'phase_deg': inj_phase_deg,
            'dc_i': inj_dc_i,
            'dc_q': inj_dc_q,
        },
        'solved': {
            'gain_q14': sol['gain_q14'],
            'gain_q_q14': sol['gain_q_q14'],
            'phase_q14': sol['phase_q14'],
            'est_gain_ratio': round(sol['est_gain_ratio'], 6),
            'est_phase_deg': round(sol['est_phase_deg'], 4),
            'csr_0x44_rx_iq_gain_phs': f'0x{reg_0x44:08X}',
            'csr_0x48_rx_iq_gain_q': f'0x{reg_0x48:08X}',
        },
        'metrics': {
            'irr_before_db': round(irr_before_db, 2),
            'irr_after_db': round(irr_after_db, 2),
            'irr_gain_db': round(irr_gain_db, 2),
            'ofdm_evm_before_db': round(evm_before_db, 2),
            'ofdm_evm_after_db': round(evm_after_db, 2),
        },
        'passed': bool(passed),
    }
    return res


def _devmem_r(ip, user, env, offset, bsh):
    return int(bsh(ip, user, env, f'devmem 0x{BASE_ADDR + offset:08X}'), 16)


def _devmem_w(ip, user, env, offset, val, bsh):
    bsh(ip, user, env, f'devmem 0x{BASE_ADDR + offset:08X} 32 0x{val:08X}')


def _capture_rx_iio(ip, num_samples=65536, discard=8192):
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


def run_live_board(args):
    """Run closed-loop AD9361 internal-loopback RX I/Q calibration on a PlutoSky board."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib'))
    from board_ssh import bsh, cleanup_askpass, ensure_askpass
    from gnuradio import blocks, gr, iio

    env, tmp_ask = ensure_askpass(args.password, args.board_ip, args.user)
    phy_dev = None
    orig_rate = None
    orig_ctrl = None
    orig_0x44 = None
    orig_0x48 = None
    tb = None
    applied = False

    try:
        magic = _devmem_r(args.board_ip, args.user, env, 0x00, bsh)
        if magic != 0x44464531:
            raise RuntimeError(f'Unexpected MAGIC_ID 0x{magic:08X} (expected 0x44464531)')

        phy_dev = bsh(
            args.board_ip, args.user, env,
            'for d in /sys/bus/iio/devices/iio:device*; do '
            '[ "$(cat $d/name 2>/dev/null)" = ad9361-phy ] && basename $d && break; done',
        )
        orig_rate = bsh(
            args.board_ip, args.user, env,
            f'cat /sys/bus/iio/devices/{phy_dev}/in_voltage_sampling_frequency',
        )
        orig_ctrl = _devmem_r(args.board_ip, args.user, env, CSR_CTRL, bsh)
        orig_0x44 = _devmem_r(args.board_ip, args.user, env, CSR_RX_IQ_GAIN_PHS, bsh)
        orig_0x48 = _devmem_r(args.board_ip, args.user, env, CSR_RX_IQ_GAIN_Q, bsh)

        buf_len = 4096
        n = np.arange(buf_len, dtype=np.float64)
        cycles = max(1, round(args.tone_hz * buf_len / args.sample_rate))
        tone = (800.0 / 2048.0) * np.exp(1j * 2.0 * math.pi * cycles * n / buf_len)
        tx_c = tone.astype(np.complex64)

        bsh(args.board_ip, args.user, env, f'echo 1 > /sys/kernel/debug/iio/{phy_dev}/loopback')
        # Measure baseline with RX DC blocker ON, TX bypass ON, RX IQ comp OFF
        ctrl_base = (orig_ctrl & ~0x107) | 0x06  # RX_BYPASS=0, TX_BYPASS=1, RX_DC_EN=1, RX_IQ_EN=0
        _devmem_w(args.board_ip, args.user, env, CSR_CTRL, ctrl_base, bsh)
        _devmem_w(args.board_ip, args.user, env, CSR_STAT_CTRL, 0x1, bsh)

        tb = gr.top_block()
        src = blocks.vector_source_c(tx_c.tolist(), True)
        sink = iio.fmcomms2_sink_fc32(f'ip:{args.board_ip}', [True, True], buf_len * 2, True)
        sink.set_samplerate(int(args.sample_rate))
        sink.set_bandwidth(int(args.sample_rate * 0.8))
        sink.set_frequency(int(args.freq))
        sink.set_attenuation(0, 10.0)
        sink.set_filter_params('Auto', '', 0, 0)
        tb.connect(src, sink)
        tb.start()
        time.sleep(0.45)

        cap_off = _capture_rx_iio(args.board_ip, args.num_samples, args.discard)
        irr_before_db = measure_tone_irr_db(cap_off[:, 0], cap_off[:, 1])
        sol = solve_iq_blind(cap_off[:, 0], cap_off[:, 1])

        if args.dry_run:
            pred_i, pred_q = dfe_iq_comp_q14(
                cap_off[:, 0], cap_off[:, 1],
                sol['gain_q14'], sol['gain_q_q14'], sol['phase_q14'],
            )
            irr_after_db = measure_tone_irr_db(pred_i, pred_q)
            irr_gain_db = irr_after_db - irr_before_db
            reg_0x44, reg_0x48 = pack_rx_iq_csrs(
                sol['gain_q14'], sol['gain_q_q14'], sol['phase_q14']
            )
            return {
                'mode': 'live-dry-run',
                'board_ip': args.board_ip,
                'dry_run': True,
                'solved': {
                    'gain_q14': sol['gain_q14'],
                    'gain_q_q14': sol['gain_q_q14'],
                    'phase_q14': sol['phase_q14'],
                    'est_gain_ratio': round(sol['est_gain_ratio'], 6),
                    'est_phase_deg': round(sol['est_phase_deg'], 4),
                    'csr_0x44_rx_iq_gain_phs': f'0x{reg_0x44:08X}',
                    'csr_0x48_rx_iq_gain_q': f'0x{reg_0x48:08X}',
                },
                'metrics': {
                    'irr_before_db': round(irr_before_db, 2),
                    'predicted_irr_after_db': round(irr_after_db, 2),
                    'predicted_irr_gain_db': round(irr_gain_db, 2),
                },
                'passed': bool(irr_after_db > 45.0),
            }

        ctrl_iq = ctrl_base | 0x100  # RX_IQ_EN=1
        irr_after_db = irr_before_db
        for _ in range(max(1, args.iterations)):
            reg_0x44, reg_0x48 = pack_rx_iq_csrs(
                sol['gain_q14'], sol['gain_q_q14'], sol['phase_q14']
            )
            _devmem_w(args.board_ip, args.user, env, CSR_RX_IQ_GAIN_PHS, reg_0x44, bsh)
            _devmem_w(args.board_ip, args.user, env, CSR_RX_IQ_GAIN_Q, reg_0x48, bsh)
            _devmem_w(args.board_ip, args.user, env, CSR_CTRL, ctrl_iq, bsh)
            time.sleep(0.20)
            cap_on = _capture_rx_iio(args.board_ip, args.num_samples, args.discard)
            irr_after_db = measure_tone_irr_db(cap_on[:, 0], cap_on[:, 1])
            if irr_after_db >= 65.0:
                break
            sol = compose_q14_matrices(solve_iq_blind(cap_on[:, 0], cap_on[:, 1]), sol)

        applied = True
        reg_0x44, reg_0x48 = pack_rx_iq_csrs(
            sol['gain_q14'], sol['gain_q_q14'], sol['phase_q14']
        )
        return {
            'mode': 'live-apply',
            'board_ip': args.board_ip,
            'dry_run': False,
            'solved': {
                'gain_q14': sol['gain_q14'],
                'gain_q_q14': sol['gain_q_q14'],
                'phase_q14': sol['phase_q14'],
                'est_gain_ratio': round(sol['est_gain_ratio'], 6),
                'est_phase_deg': round(sol['est_phase_deg'], 4),
                'csr_0x44_rx_iq_gain_phs': f'0x{reg_0x44:08X}',
                'csr_0x48_rx_iq_gain_q': f'0x{reg_0x48:08X}',
            },
            'metrics': {
                'irr_before_db': round(irr_before_db, 2),
                'irr_after_db': round(irr_after_db, 2),
                'irr_gain_db': round(irr_after_db - irr_before_db, 2),
            },
            'passed': bool(irr_after_db > 45.0),
        }
    finally:
        if tb is not None:
            try:
                tb.stop()
                tb.wait()
                tb.disconnect_all()
            except Exception:
                pass
            del tb
            gc.collect()
        if args.dry_run or not applied:
            for off, val in ((CSR_CTRL, orig_ctrl), (CSR_RX_IQ_GAIN_PHS, orig_0x44), (CSR_RX_IQ_GAIN_Q, orig_0x48)):
                if val is not None:
                    try:
                        _devmem_w(args.board_ip, args.user, env, off, val, bsh)
                    except Exception:
                        pass
        if phy_dev:
            try:
                bsh(args.board_ip, args.user, env, f'echo 0 > /sys/kernel/debug/iio/{phy_dev}/loopback')
            except Exception:
                pass
            if orig_rate:
                try:
                    bsh(
                        args.board_ip, args.user, env,
                        f'echo {orig_rate} > /sys/bus/iio/devices/{phy_dev}/in_voltage_sampling_frequency',
                    )
                except Exception:
                    pass
        cleanup_askpass(tmp_ask)


def main():
    ap = argparse.ArgumentParser(
        description='Closed-loop blind RX I/Q imbalance calibrator for dfe_iq_comp.v.'
    )
    ap.add_argument('--selftest', action='store_true', help='Run deterministic offline selftest')
    ap.add_argument('--board-ip', default=None, help='PlutoSky board IP for live loopback calibration')
    ap.add_argument('--dry-run', action='store_true', help='Solve CSRs without writing to board')
    ap.add_argument('--user', default=os.environ.get('BOARD_USER', 'root'))
    ap.add_argument('--password', default=os.environ.get('BOARD_PASS', 'analog'))
    ap.add_argument('--sample-rate', type=int, default=4_000_000)
    ap.add_argument('--freq', type=float, default=2.45e9)
    ap.add_argument('--tone-hz', type=float, default=200_000.0)
    ap.add_argument('--num-samples', type=int, default=65536)
    ap.add_argument('--discard', type=int, default=8192)
    ap.add_argument('--iterations', type=int, default=2)
    ap.add_argument('--output', default=None, help='Optional path to write JSON summary')
    args = ap.parse_args()

    if not args.selftest and not args.board_ip:
        ap.error('Specify --selftest or --board-ip <ip>')
    if args.selftest and args.board_ip:
        ap.error('Specify only one of --selftest or --board-ip')

    res = run_selftest() if args.selftest else run_live_board(args)
    text = json.dumps(res, indent=2) + '\n'
    if args.output:
        out_path = Path(args.output)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(text)
    print(text, end='')
    if not res.get('passed', False):
        sys.exit(1)


if __name__ == '__main__':
    main()
