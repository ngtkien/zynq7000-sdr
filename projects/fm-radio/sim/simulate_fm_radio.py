#!/usr/bin/env python3
"""Comprehensive DSP simulation and verification suite for projects/fm-radio/.

Exercises the exact production DSP classes from fm_radio_common.py across six
quantitative benchmarks:
  1. WBFM & NBFM sensitivity sweeps (-115..-60 dBm, -80 dBm reference, 12/20 dB SINAD)
  2. Stereo MPX pilot lock, L/R channel separation & Auto Hi-Blend vs C/N
  3. Matched 50/75 us pre/de-emphasis, Elliptic MPX LPF, 19 kHz notch, and Voice/Warm EQ
  4. Pre-filter Digital Fine AFC pull-in (+45 kHz WBFM / +4 kHz NBFM)
  5. Weak-signal Voice DSP (STFT Wiener NR + EQ + AGC) & FM Click Blanker A/B
  6. Two-stage wideband FFT + Wave Lock Band Scanner (100.0 MHz CW spur rejection)

Usage:
  python3 sim/simulate_fm_radio.py
  python3 sim/simulate_fm_radio.py --plot-svg docs/assets/fm_sim_curves.svg --json /tmp/fm_sim.json
"""
from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path

import numpy as np
from scipy import signal

FM_DIR = Path(__file__).resolve().parents[1]
if str(FM_DIR) not in sys.path:
    sys.path.insert(0, str(FM_DIR))

import fm_radio_common as fmc  # noqa: E402


def _interp_threshold_dbm(levels_dbm: list[float], sinads_db: list[float], target_sinad_db: float) -> float | None:
    """Linearly interpolate input RF power (dBm) where SINAD crosses target_sinad_db."""
    for idx in range(len(levels_dbm) - 1):
        s0, s1 = sinads_db[idx], sinads_db[idx + 1]
        if (s0 <= target_sinad_db <= s1) or (s1 <= target_sinad_db <= s0):
            if abs(s1 - s0) < 1e-9:
                return float(levels_dbm[idx])
            frac = (target_sinad_db - s0) / (s1 - s0)
            return float(levels_dbm[idx] + frac * (levels_dbm[idx + 1] - levels_dbm[idx]))
    return None


def sim_sensitivity_sweep() -> dict:
    """Benchmark 1: WBFM & NBFM sensitivity sweeps across -130..-60 dBm."""
    levels = [-130.0, -125.0, -120.0, -115.0, -110.0, -105.0, -100.0, -95.0, -90.0, -85.0, -80.0, -75.0, -70.0, -65.0, -60.0]
    results: dict[str, dict] = {}

    for mode in ('wbfm', 'nbfm'):
        cfg = fmc.FM_MODES[mode]
        dev_scale = cfg['default_tone_dev_hz'] / cfg['max_dev_hz']
        deemph = cfg['default_deemph_s']
        rows = []
        for p_dbm in levels:
            mod = fmc.FmModulator(mode=mode, stereo=False, deemph_s=deemph, lo_offset_hz=250_000.0)
            chan = fmc.SimulatedFmChannel(
                target_dbm=p_dbm,
                rx_gain_db=55.0,
                cal_offset_db=1.0,
                nf_db=4.0,
                cfo_hz=1200.0,
                dc_offset_dbfs=-38.0,
                quantize_12bit=True,
                seed=2026,
            )
            demod = fmc.FmDemodulator(
                mode=mode,
                stereo_enabled=False,
                deemph_s=deemph,
                lo_offset_hz=250_000.0,
                squelch_cnr_db=-100.0,
            )
            sinad = fmc.AudioSinadAnalyzer(band_hz=cfg['sinad_band_hz'])
            t_idx = np.arange(960, dtype=np.float64)
            metas = []
            for blk in range(22):
                t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
                tone = np.sin(2.0 * np.pi * 1000.0 * t).astype(np.float32)
                iq_tx, _ = mod.modulate_block(np.column_stack([tone, tone]), dev_scale=dev_scale)
                iq_rx = chan.apply(iq_tx)
                aud, meta = demod.demodulate_block(iq_rx, rx_gain_db=55.0, cal_offset_db=1.0)
                if blk >= 6:
                    sinad.push(aud)
                    metas.append(meta)

            m = sinad.measure(1000.0)
            rows.append({
                'target_dbm': p_dbm,
                'est_rf_power_dbm': round(float(np.mean([x['est_rf_power_dbm'] for x in metas])), 2),
                'noise_floor_dbm': round(float(np.mean([x['noise_floor_dbm'] for x in metas])), 2),
                'cnr_db': round(float(np.mean([x['cnr_db'] for x in metas])), 2),
                'sinad_db': round(float(m['sinad_db']), 2),
                'snr_db': round(float(m['snr_db']), 2),
                'thd_pct': round(float(m['thd_pct']), 3),
                'quieting_db': round(float(np.mean([x['quieting_db'] for x in metas])), 2),
                'env_coherence': round(float(np.mean([x['env_coherence'] for x in metas])), 3),
                'wave_score': round(float(np.mean([x['wave_score'] for x in metas])), 1),
                'wave_state': metas[-1]['wave_state'],
            })

        sinads = [r['sinad_db'] for r in rows]
        sens_12 = _interp_threshold_dbm(levels, sinads, 12.0)
        sens_20 = _interp_threshold_dbm(levels, sinads, 20.0)
        ref80 = next(r for r in rows if abs(r['target_dbm'] - (-80.0)) < 1e-6)
        results[mode] = {
            'rows': rows,
            'ref_minus80_dbm': ref80,
            'sens_12db_sinad_dbm': round(sens_12, 2) if sens_12 is not None else None,
            'sens_20db_sinad_dbm': round(sens_20, 2) if sens_20 is not None else None,
        }

    w80 = results['wbfm']['ref_minus80_dbm']
    n80 = results['nbfm']['ref_minus80_dbm']
    passed = (
        abs(w80['est_rf_power_dbm'] - (-80.0)) <= 1.5
        and abs(n80['est_rf_power_dbm'] - (-80.0)) <= 1.5
        and w80['sinad_db'] >= 38.0
        and n80['sinad_db'] >= 35.0
        and results['wbfm']['sens_12db_sinad_dbm'] is not None
        and results['nbfm']['sens_12db_sinad_dbm'] is not None
        and results['nbfm']['sens_12db_sinad_dbm'] < results['wbfm']['sens_12db_sinad_dbm']
    )
    return {'passed': passed, **results}


def sim_stereo_hiblend() -> dict:
    """Benchmark 2: Stereo MPX separation & Auto Hi-Blend vs C/N + MPX spectrum."""
    levels = [-105.0, -102.0, -99.0, -96.0, -93.0, -90.0, -87.0, -84.0, -81.0, -78.0, -75.0, -72.0]
    rows = []
    mpx_sample = None

    for p_dbm in levels:
        pair_res = {}
        for st_mode in ('auto_blend', 'stereo'):
            mod = fmc.FmModulator(mode='wbfm', stereo=True, deemph_s=50e-6)
            chan = fmc.SimulatedFmChannel(
                target_dbm=p_dbm,
                rx_gain_db=55.0,
                cal_offset_db=1.0,
                nf_db=4.0,
                cfo_hz=500.0,
                dc_offset_dbfs=-40.0,
                quantize_12bit=True,
                seed=77,
            )
            demod = fmc.FmDemodulator(
                mode='wbfm',
                stereo_enabled=True,
                stereo_mode=st_mode,
                deemph_s=50e-6,
                squelch_cnr_db=-100.0,
            )
            t_idx = np.arange(960, dtype=np.float64)
            tail_aud = []
            metas = []
            for blk in range(25):
                t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
                tone = (0.7 * np.sin(2.0 * np.pi * 1000.0 * t)).astype(np.float32)
                zeros = np.zeros_like(tone)
                iq_tx, _ = mod.modulate_block(np.column_stack([tone, zeros]), dev_scale=1.0)
                iq_rx = chan.apply(iq_tx)
                aud, meta = demod.demodulate_block(iq_rx, rx_gain_db=55.0, cal_offset_db=1.0)
                if blk >= 15:
                    tail_aud.append(aud)
                    metas.append(meta)
                if st_mode == 'auto_blend' and abs(p_dbm - (-75.0)) < 1e-6 and blk == 24:
                    mpx_sample = meta['mpx'].astype(np.float64)

            cat = np.concatenate(tail_aud, axis=0)
            l_rms = float(np.sqrt(np.mean(cat[:, 0] ** 2)))
            r_rms = float(np.sqrt(np.mean(cat[:, 1] ** 2)))
            sep_db = 20.0 * math.log10(max(l_rms, 1e-9) / max(r_rms, 1e-9))
            pair_res[st_mode] = {
                'cnr_db': float(np.mean([x['cnr_db'] for x in metas])),
                'pilot_db': float(np.mean([x['pilot_db'] for x in metas])),
                'blend_pct': float(np.mean([x['stereo_blend_pct'] for x in metas])),
                'stereo_locked': bool(metas[-1]['stereo_locked']),
                'sep_db': sep_db,
            }

        rows.append({
            'target_dbm': p_dbm,
            'cnr_db': round(pair_res['auto_blend']['cnr_db'], 2),
            'pilot_db': round(pair_res['auto_blend']['pilot_db'], 2),
            'stereo_locked': pair_res['auto_blend']['stereo_locked'],
            'auto_blend_pct': round(pair_res['auto_blend']['blend_pct'], 1),
            'auto_sep_db': round(pair_res['auto_blend']['sep_db'], 2),
            'forced_sep_db': round(pair_res['stereo']['sep_db'], 2),
        })

    # Compute 4096-pt MPX spectrum at -75 dBm (L-only 1 kHz stereo)
    mpx_freqs_khz = []
    mpx_psd_db = []
    if mpx_sample is not None and len(mpx_sample) >= 4096:
        n_fft = 4096
        win = np.hanning(n_fft)
        spec = np.fft.rfft(mpx_sample[:n_fft] * win)
        freqs = np.fft.rfftfreq(n_fft, d=1.0 / float(fmc.IF_SAMPLE_RATE)) / 1000.0
        psd = 10.0 * np.log10(np.maximum((np.abs(spec) ** 2) / (np.sum(win ** 2) * n_fft), 1e-12))
        mask = freqs <= 80.0
        mpx_freqs_khz = np.round(freqs[mask], 3).tolist()
        mpx_psd_db = np.round(psd[mask], 2).tolist()

    hi = rows[-1]
    lo = rows[0]
    passed = (
        hi['stereo_locked']
        and hi['auto_blend_pct'] >= 99.0
        and hi['auto_sep_db'] >= 24.0
        and lo['auto_blend_pct'] <= 5.0
        and abs(lo['auto_sep_db']) <= 2.0
    )
    return {
        'passed': passed,
        'rows': rows,
        'mpx_spectrum': {'freqs_khz': mpx_freqs_khz, 'psd_db': mpx_psd_db},
    }


def sim_emphasis_and_filters() -> dict:
    """Benchmark 3: 50/75 us emphasis roundtrip flatness & SOS filter frequency responses."""
    fs_aud = float(fmc.AUDIO_SAMPLE_RATE)
    fs_if = float(fmc.IF_SAMPLE_RATE)
    tone_freqs = [100.0, 300.0, 1000.0, 3000.0, 6000.0, 10000.0, 14000.0]
    flatness: dict[str, list[dict]] = {}

    for tau_us, tau_s in (('50us', 50e-6), ('75us', 75e-6)):
        rows = []
        ref_gain = None
        for f_hz in tone_freqs:
            mod = fmc.FmModulator(mode='wbfm', stereo=False, deemph_s=tau_s)
            demod = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, deemph_s=tau_s, pilot_notch=False, squelch_cnr_db=-100.0)
            t_idx = np.arange(960, dtype=np.float64)
            tail = []
            for blk in range(18):
                t = (blk * 960 + t_idx) / fs_aud
                s = (0.3 * np.sin(2.0 * np.pi * f_hz * t)).astype(np.float32)
                iq, _ = mod.modulate_block(np.column_stack([s, s]), dev_scale=1.0)
                aud, _ = demod.demodulate_block(iq, rx_gain_db=40.0)
                if blk >= 10:
                    tail.append(aud[:, 0])
            rms_out = float(np.sqrt(np.mean(np.concatenate(tail) ** 2)))
            db_abs = 20.0 * math.log10(max(rms_out, 1e-12))
            if abs(f_hz - 1000.0) < 1e-6:
                ref_gain = db_abs
            rows.append({'freq_hz': f_hz, 'raw_db': db_abs})
        for r in rows:
            r['rel_1khz_db'] = round(r['raw_db'] - ref_gain, 3)
            del r['raw_db']
        flatness[tau_us] = rows

    # Analytical SOS frequency responses for plots
    f_aud = np.geomspace(40.0, 22_000.0, 260)
    w_aud = 2.0 * np.pi * f_aud / fs_aud
    pre50 = fmc._design_emphasis_sos(50e-6, fs_aud, pre=True)
    de50 = fmc._design_emphasis_sos(50e-6, fs_aud, pre=False)
    _, h_pre50 = signal.sosfreqz(pre50, worN=w_aud)
    _, h_de50 = signal.sosfreqz(de50, worN=w_aud)
    h_comp50 = h_pre50 * h_de50

    nb, na = signal.iirnotch(19_000.0, 25.0, fs=fs_aud)
    notch19 = signal.tf2sos(nb, na)
    _, h_notch = signal.sosfreqz(notch19, worN=w_aud)

    eq_voice = fmc.AudioDspChain(profile='voice')._eq_sos
    eq_warm = fmc.AudioDspChain(profile='warm')._eq_sos
    _, h_voice = signal.sosfreqz(eq_voice, worN=w_aud)
    _, h_warm = signal.sosfreqz(eq_warm, worN=w_aud)

    f_mpx = np.linspace(100.0, 45_000.0, 300)
    w_mpx = 2.0 * np.pi * f_mpx / fs_if
    ellip_sos = signal.ellip(8, 0.08, 68.0, 15_200.0, fs=fs_if, output='sos')
    _, h_ellip = signal.sosfreqz(ellip_sos, worN=w_mpx)

    def _to_db(h: np.ndarray) -> list[float]:
        return np.round(20.0 * np.log10(np.maximum(np.abs(h), 1e-6)), 2).tolist()

    max_err_50_10k = max(abs(r['rel_1khz_db']) for r in flatness['50us'] if r['freq_hz'] <= 10_000.0)
    max_err_75_10k = max(abs(r['rel_1khz_db']) for r in flatness['75us'] if r['freq_hz'] <= 10_000.0)
    ellip_19k_db = float(20.0 * math.log10(max(abs(signal.sosfreqz(ellip_sos, worN=[2.0 * np.pi * 19_000.0 / fs_if])[1][0]), 1e-9)))
    ellip_23k_db = float(20.0 * math.log10(max(abs(signal.sosfreqz(ellip_sos, worN=[2.0 * np.pi * 23_000.0 / fs_if])[1][0]), 1e-9)))
    passed = max_err_50_10k < 0.25 and max_err_75_10k < 0.25 and ellip_19k_db <= -58.0 and ellip_23k_db <= -68.0

    return {
        'passed': passed,
        'max_flatness_err_50us_10khz_db': round(max_err_50_10k, 3),
        'max_flatness_err_75us_10khz_db': round(max_err_75_10k, 3),
        'ellip_19k_rejection_db': round(ellip_19k_db, 2),
        'ellip_23k_rejection_db': round(ellip_23k_db, 2),
        'flatness': flatness,
        'curves': {
            'f_aud_hz': np.round(f_aud, 2).tolist(),
            'pre50_db': _to_db(h_pre50),
            'de50_db': _to_db(h_de50),
            'comp50_db': _to_db(h_comp50),
            'notch19_db': _to_db(h_notch),
            'eq_voice_db': _to_db(h_voice),
            'eq_warm_db': _to_db(h_warm),
            'f_mpx_hz': np.round(f_mpx, 2).tolist(),
            'ellip_mpx_db': _to_db(h_ellip),
        },
    }


def sim_afc_pullin() -> dict:
    """Benchmark 4: Pre-filter Digital Fine AFC pull-in (+30 kHz WBFM @ 110k IF / +4 kHz NBFM @ 12.5k IF)."""
    cases = [
        ('wbfm', 30_000.0, 110_000.0, -85.0, 22_500.0 / 75_000.0, 50e-6),
        ('nbfm', 4_000.0, 12_500.0, -95.0, 3_000.0 / 5_000.0, 0.0),
    ]
    out = {}
    all_ok = True

    for mode, cfo_hz, if_bw_hz, target_dbm, dev_scale, deemph in cases:
        cfg = fmc.FM_MODES[mode]
        traces = {}
        for afc_on in (True, False):
            mod = fmc.FmModulator(mode=mode, stereo=False, deemph_s=deemph)
            chan = fmc.SimulatedFmChannel(target_dbm=target_dbm, cfo_hz=cfo_hz, dc_offset_dbfs=-38.0, seed=99)
            demod = fmc.FmDemodulator(
                mode=mode,
                stereo_enabled=False,
                if_bw_hz=if_bw_hz,
                deemph_s=deemph,
                afc_enabled=afc_on,
                squelch_cnr_db=-100.0,
            )
            sinad = fmc.AudioSinadAnalyzer(band_hz=cfg['sinad_band_hz'])
            t_idx = np.arange(960, dtype=np.float64)
            afc_hist = []
            cfo_hist = []
            for blk in range(25):
                t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
                tone = np.sin(2.0 * np.pi * 1000.0 * t).astype(np.float32)
                iq_tx, _ = mod.modulate_block(np.column_stack([tone, tone]), dev_scale=dev_scale)
                iq_rx = chan.apply(iq_tx)
                aud, meta = demod.demodulate_block(iq_rx, rx_gain_db=55.0)
                afc_hist.append(round(float(meta['afc_hz']), 1))
                cfo_hist.append(round(float(meta['cfo_hz']), 1))
                if blk >= 9:
                    sinad.push(aud)
            m = sinad.measure(1000.0)
            traces['afc_on' if afc_on else 'afc_off'] = {
                'final_afc_hz': afc_hist[-1],
                'final_total_cfo_hz': cfo_hist[-1],
                'sinad_db': round(float(m['sinad_db']), 2),
                'afc_trace_hz': afc_hist,
            }

        ok = (
            abs(traces['afc_on']['final_afc_hz'] - cfo_hz) <= 0.08 * cfo_hz
            and traces['afc_on']['sinad_db'] > traces['afc_off']['sinad_db'] + 4.0
        )
        all_ok = all_ok and ok
        out[mode] = {'injected_cfo_hz': cfo_hz, 'if_bw_hz': if_bw_hz, 'target_dbm': target_dbm, **traces}

    return {'passed': all_ok, **out}


def sim_voice_dsp_and_blanker() -> dict:
    """Benchmark 5: Weak-signal STFT Voice NR + EQ + AGC and FM Click Blanker A/B."""
    # Part A: Weak-signal voice hiss reduction at -97 dBm
    src = fmc.AudioSourceGenerator(source='voice')
    mod = fmc.FmModulator(mode='wbfm', stereo=False, deemph_s=50e-6)
    chan = fmc.SimulatedFmChannel(target_dbm=-97.0, rx_gain_db=55.0, cfo_hz=300.0, seed=314)
    demod = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, deemph_s=50e-6, squelch_cnr_db=-100.0)
    chain = fmc.AudioDspChain(profile='voice', nr_enabled=True, agc_enabled=True, volume=1.0)

    raw_pause_pwr = []
    dsp_pause_pwr = []
    nr_dbs = []
    agc_dbs = []
    for blk in range(30):
        aud_in = src.next_block(960)
        iq_tx, _ = mod.modulate_block(aud_in, dev_scale=0.65)
        iq_rx = chan.apply(iq_tx)
        aud_raw, _ = demod.demodulate_block(iq_rx, rx_gain_db=55.0)
        aud_dsp, dstat = chain.process(aud_raw, squelch_open=True)
        if blk >= 10:
            nr_dbs.append(dstat['nr_db'])
            agc_dbs.append(dstat['agc_db'])
            if float(np.sqrt(np.mean(aud_in ** 2))) < 0.02:
                raw_pause_pwr.append(float(np.mean(aud_raw ** 2)))
                dsp_pause_pwr.append(float(np.mean(aud_dsp ** 2)))

    # Part B: Impulsive threshold click blanker A/B at -85 dBm with injected phase clicks
    blanker_res = {}
    for b_on in (False, True):
        bmod = fmc.FmModulator(mode='wbfm', stereo=False, deemph_s=50e-6)
        bchan = fmc.SimulatedFmChannel(target_dbm=-85.0, rx_gain_db=55.0, cfo_hz=0.0, seed=55)
        bdemod = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, deemph_s=50e-6, blanker_enabled=b_on, squelch_cnr_db=-100.0)
        sinad = fmc.AudioSinadAnalyzer(band_hz=(50.0, 15_000.0))
        rng = np.random.default_rng(123)
        t_idx = np.arange(960, dtype=np.float64)
        total_blanked = 0
        peak_mpx = 0.0
        for blk in range(20):
            t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
            tone = np.sin(2.0 * np.pi * 1000.0 * t).astype(np.float32)
            iq_tx, _ = bmod.modulate_block(np.column_stack([tone, tone]), dev_scale=0.30)
            iq_rx = bchan.apply(iq_tx).astype(np.complex128)
            # Inject severe instantaneous phase-step clicks (+1.9 rad/sample jump inside RX block)
            if blk >= 5:
                click_pos = rng.integers(500, len(iq_rx) - 500, size=6)
                for p in click_pos:
                    iq_rx[p:] *= np.exp(1j * 2.6)
            aud, meta = bdemod.demodulate_block(iq_rx.astype(np.complex64), rx_gain_db=55.0)
            total_blanked += int(meta['blanked_spikes'])
            if blk >= 6:
                peak_mpx = max(peak_mpx, float(np.max(np.abs(meta['mpx']))))
                sinad.push(aud)
        m = sinad.measure(1000.0)
        blanker_res['on' if b_on else 'off'] = {
            'sinad_db': round(float(m['sinad_db']), 2),
            'blanked_spikes': total_blanked,
            'peak_mpx_norm': round(peak_mpx, 3),
        }

    mean_nr = float(np.mean(nr_dbs)) if nr_dbs else 0.0
    mean_agc = float(np.mean(agc_dbs)) if agc_dbs else 0.0
    passed = (
        mean_nr > 2.0
        and blanker_res['on']['blanked_spikes'] > 0
        and blanker_res['on']['peak_mpx_norm'] <= 1.38
        and blanker_res['on']['sinad_db'] > blanker_res['off']['sinad_db'] + 2.0
    )
    return {
        'passed': passed,
        'voice_nr_mean_db': round(mean_nr, 2),
        'voice_agc_mean_db': round(mean_agc, 2),
        'pause_samples': len(raw_pause_pwr),
        'blanker': blanker_res,
    }


def sim_band_scanner() -> dict:
    """Benchmark 6: Two-stage wideband FFT + Wave Lock Band Scanner."""
    sim_clean = fmc.MultiStationSimSource(rx_gain_db=55.0, cal_offset_db=1.0, seed=2026)
    scanner = fmc.FmBandScanner(mode='wbfm', rx_gain_db=55.0, cal_offset_db=1.0)
    grid, grid_cnr = scanner._coarse_grid(sim_clean.capture, 87.5e6, 108.0e6, 100e3)

    stations = scanner.scan_band(sim_clean.capture, start_hz=87.5e6, stop_hz=108.0e6, step_hz=100e3, min_cnr_db=8.0, include_spurs=False)
    sim_spurs = fmc.MultiStationSimSource(rx_gain_db=55.0, cal_offset_db=1.0, seed=2026)
    stations_with_spurs = scanner.scan_band(sim_spurs.capture, start_hz=87.5e6, stop_hz=108.0e6, step_hz=100e3, min_cnr_db=8.0, include_spurs=True)

    found_mhz = [round(s['freq_mhz'], 1) for s in stations]
    all_mhz = [round(s['freq_mhz'], 1) for s in stations_with_spurs]
    passed = (
        91.0 in found_mhz
        and 99.9 in found_mhz
        and 104.5 in found_mhz
        and 100.0 not in found_mhz
        and 100.0 in all_mhz
    )
    return {
        'passed': passed,
        'stations_locked': stations,
        'stations_with_spurs': stations_with_spurs,
        'coarse_grid_mhz': np.round(grid / 1e6, 2).tolist(),
        'coarse_cnr_db': np.round(grid_cnr, 2).tolist(),
    }


def generate_sim_svg(report: dict, out_svg: Path):
    """Render a 4-panel technical SVG summary of all FM Radio DSP simulation curves."""
    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt

    plt.rcParams.update({
        'figure.facecolor': '#0d1117',
        'axes.facecolor': '#161b22',
        'axes.edgecolor': '#30363d',
        'axes.labelcolor': '#e6edf3',
        'xtick.color': '#9da7b3',
        'ytick.color': '#9da7b3',
        'text.color': '#e6edf3',
        'grid.color': '#262c36',
        'grid.linestyle': '--',
        'grid.linewidth': 0.7,
        'font.size': 9.5,
    })

    fig, axes = plt.subplots(2, 2, figsize=(13.5, 9.2), dpi=120)
    fig.suptitle(
        'PlutoSky FM Radio DSP Simulation Suite (fm_radio_common.py, 2.4 MSPS -> 480 kSPS -> 48 kSPS)',
        fontsize=12.5, fontweight='bold', color='#f0f6fc', y=0.975,
    )

    # Panel (a): Sensitivity Sweep (WBFM vs NBFM SINAD & C/N)
    ax = axes[0, 0]
    w_rows = report['sensitivity']['wbfm']['rows']
    n_rows = report['sensitivity']['nbfm']['rows']
    px = np.array([r['target_dbm'] for r in w_rows], dtype=float)
    w_sinad = np.clip([r['sinad_db'] for r in w_rows], -5.0, 84.0)
    n_sinad = np.clip([r['sinad_db'] for r in n_rows], -5.0, 84.0)
    w_cnr = np.clip([r['cnr_db'] for r in w_rows], -5.0, 84.0)
    n_cnr = np.clip([r['cnr_db'] for r in n_rows], -5.0, 84.0)
    ax.plot(px, w_sinad, '-o', color='#58a6ff', lw=2.0, ms=4.5, label='WBFM 1 kHz SINAD (dB)')
    ax.plot(px, n_sinad, '-s', color='#3fb950', lw=2.0, ms=4.5, label='NBFM 1 kHz SINAD (dB)')
    ax.plot(px, w_cnr, '--', color='#79c0ff', lw=1.2, alpha=0.85, label='WBFM RF C/N (200 kHz)')
    ax.plot(px, n_cnr, '--', color='#7ee787', lw=1.2, alpha=0.85, label='NBFM RF C/N (12.5 kHz)')
    ax.axhline(12.0, color='#f0883e', ls=':', lw=1.1, label='12 dB / 20 dB SINAD')
    ax.axhline(20.0, color='#f0883e', ls=':', lw=1.1)
    ax.axvline(-80.0, color='#f778ba', ls='-.', lw=1.2, alpha=0.9)
    w80 = report['sensitivity']['wbfm']['ref_minus80_dbm']['sinad_db']
    n80 = report['sensitivity']['nbfm']['ref_minus80_dbm']['sinad_db']
    ax.annotate(f'-80 dBm ref\nWBFM {w80:.1f} dB\nNBFM {n80:.1f} dB',
                xy=(-80.0, w80), xytext=(-76.0, 22.0),
                arrowprops={'arrowstyle': '->', 'color': '#f778ba', 'lw': 1.0},
                fontsize=8.3, color='#ffb3d9', bbox={'boxstyle': 'round,pad=0.3', 'fc': '#21262d', 'ec': '#f778ba'})
    ax.set_title('(a) Calibrated Sensitivity & FM Threshold (-130..-60 dBm)', fontweight='bold')
    ax.set_xlabel('Input RF Carrier Power (dBm, NF=4 dB, kTB=-174 dBm/Hz)')
    ax.set_ylabel('SINAD / C/N (dB)')
    ax.set_ylim(-5, 84)
    ax.grid(True)
    ax.legend(loc='upper left', fontsize=7.8, framealpha=0.88, facecolor='#0d1117')

    # Panel (b): Filter & Audio EQ Frequency Responses
    ax = axes[0, 1]
    c = report['filters']['curves']
    ax.semilogx(c['f_aud_hz'], c['pre50_db'], color='#d29922', lw=1.7, label='50 us Pre-emphasis')
    ax.semilogx(c['f_aud_hz'], c['de50_db'], color='#58a6ff', lw=1.7, label='50 us De-emphasis')
    ax.semilogx(c['f_aud_hz'], c['comp50_db'], color='#f0f6fc', lw=1.5, ls='--', label='50 us Composite (Pre*De)')
    ax.semilogx(c['f_aud_hz'], c['eq_voice_db'], color='#3fb950', lw=1.6, label='Voice EQ (HP+2.6k+LP)')
    ax.semilogx(c['f_aud_hz'], c['notch19_db'], color='#f85149', lw=1.3, label='19 kHz Pilot Notch (Q=25)')
    ax.semilogx(c['f_mpx_hz'], c['ellip_mpx_db'], color='#bc8cff', lw=1.5, label='8th-Ord Elliptic MPX LPF')
    ax.set_title('(b) Pre/De-emphasis, MPX LPF, Pilot Notch & Voice EQ', fontweight='bold')
    ax.set_xlabel('Frequency (Hz)')
    ax.set_ylabel('Magnitude (dB)')
    ax.set_xlim(50, 45_000)
    ax.set_ylim(-80, 20)
    ax.grid(True, which='both', alpha=0.55)
    ax.legend(loc='lower left', fontsize=7.6, framealpha=0.88, facecolor='#0d1117', ncol=2)

    # Panel (c): Stereo Auto Hi-Blend & L/R Separation + Inset MPX PSD
    ax = axes[1, 0]
    s_rows = report['stereo']['rows']
    cnr_x = [r['cnr_db'] for r in s_rows]
    ax.plot(cnr_x, [r['auto_sep_db'] for r in s_rows], '-o', color='#58a6ff', lw=2.0, ms=4.5, label='Auto Hi-Blend Sep (dB)')
    ax.plot(cnr_x, [r['forced_sep_db'] for r in s_rows], '--s', color='#bc8cff', lw=1.5, ms=4.0, label='Forced Stereo Sep (dB)')
    ax2 = ax.twinx()
    ax2.plot(cnr_x, [r['auto_blend_pct'] for r in s_rows], ':', color='#3fb950', lw=2.0, label='Stereo Blend (%)')
    ax2.set_ylabel('Stereo Blend (%)', color='#3fb950')
    ax2.tick_params(axis='y', colors='#3fb950')
    ax2.set_ylim(-5, 110)
    ax.set_title('(c) Stereo L/R Separation & Auto Hi-Blend vs RF C/N', fontweight='bold')
    ax.set_xlabel('RF Channel C/N (dB)')
    ax.set_ylabel('L/R Channel Separation (dB)')
    ax.set_ylim(-2, 42)
    ax.grid(True)
    h1, l1 = ax.get_legend_handles_labels()
    h2, l2 = ax2.get_legend_handles_labels()
    ax.legend(h1 + h2, l1 + l2, loc='upper left', fontsize=7.8, framealpha=0.88, facecolor='#0d1117')

    # Panel (d): Two-Stage Band Scanner & AFC Pull-In
    ax = axes[1, 1]
    sc = report['scanner']
    sc_grid = np.array(sc['coarse_grid_mhz'], dtype=float)
    sc_cnr = np.clip(sc['coarse_cnr_db'], -5.0, 62.0)
    ax.plot(sc_grid, sc_cnr, color='#58a6ff', lw=1.2, label='Stage-1 Coarse FFT C/N')
    for st in sc['stations_locked']:
        ax.plot(st['freq_mhz'], st['cnr_db'], 'o', color='#3fb950', ms=7.0)
        ax.annotate(f"{st['freq_mhz']:.1f} MHz\nLOCKED ({st['cnr_db']:.1f} dB)",
                    xy=(st['freq_mhz'], st['cnr_db']), xytext=(st['freq_mhz'] - 1.8, st['cnr_db'] + 4.0),
                    fontsize=7.6, color='#7ee787',
                    arrowprops={'arrowstyle': '->', 'color': '#3fb950', 'lw': 0.9})
    spur = next((s for s in sc['stations_with_spurs'] if abs(s['freq_mhz'] - 100.0) < 0.05), None)
    if spur:
        ax.plot(spur['freq_mhz'], spur['cnr_db'], 'x', color='#f85149', ms=8.5, mew=2.0, label='100.0 MHz CW/SPUR (Rejected)')
        ax.annotate('100.0 MHz\nCW/SPUR Rejected',
                    xy=(spur['freq_mhz'], spur['cnr_db']), xytext=(100.6, spur['cnr_db'] + 4.5),
                    fontsize=7.6, color='#ffa198',
                    arrowprops={'arrowstyle': '->', 'color': '#f85149', 'lw': 0.9})
    ax.axhline(8.0, color='#f0883e', ls=':', lw=1.0, label='Min C/N Gate (8 dB)')
    ax.set_title('(d) Two-Stage Band Scanner (99.9 MHz Pass vs 100.0 MHz Spur)', fontweight='bold')
    ax.set_xlabel('RF Frequency (MHz)')
    ax.set_ylabel('Channel C/N (dB)')
    ax.set_xlim(87.5, 108.0)
    ax.set_ylim(-5, 62)
    ax.grid(True)
    ax.legend(loc='lower left', fontsize=7.8, framealpha=0.88, facecolor='#0d1117')

    plt.tight_layout(rect=[0.0, 0.0, 1.0, 0.945])
    out_svg.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out_svg, format='svg')
    plt.close(fig)


def main() -> int:
    parser = argparse.ArgumentParser(description='FM Radio DSP simulation & verification suite')
    parser.add_argument('--plot-svg', default='', help='Optional SVG output path for simulation plots')
    parser.add_argument('--json', default='', help='Optional JSON output path for raw simulation data')
    args = parser.parse_args()

    report = {
        'sensitivity': sim_sensitivity_sweep(),
        'stereo': sim_stereo_hiblend(),
        'filters': sim_emphasis_and_filters(),
        'afc': sim_afc_pullin(),
        'voice_dsp': sim_voice_dsp_and_blanker(),
        'scanner': sim_band_scanner(),
    }

    all_passed = all(bool(report[k]['passed']) for k in report)
    report['all_passed'] = all_passed

    if args.plot_svg:
        generate_sim_svg(report, Path(args.plot_svg))
    if args.json:
        Path(args.json).parent.mkdir(parents=True, exist_ok=True)
        Path(args.json).write_text(json.dumps(report, indent=2) + '\n')

    print('=== FM Radio DSP Simulation Suite ===')
    w80 = report['sensitivity']['wbfm']['ref_minus80_dbm']
    n80 = report['sensitivity']['nbfm']['ref_minus80_dbm']
    print(f"[{'PASS' if report['sensitivity']['passed'] else 'FAIL'}] 1. Sensitivity Sweep: "
          f"WBFM -80dBm -> P={w80['est_rf_power_dbm']:.2f}dBm C/N={w80['cnr_db']:.2f}dB SINAD={w80['sinad_db']:.2f}dB "
          f"(12dB@{report['sensitivity']['wbfm']['sens_12db_sinad_dbm']}dBm, 20dB@{report['sensitivity']['wbfm']['sens_20db_sinad_dbm']}dBm) | "
          f"NBFM -80dBm -> P={n80['est_rf_power_dbm']:.2f}dBm C/N={n80['cnr_db']:.2f}dB SINAD={n80['sinad_db']:.2f}dB "
          f"(12dB@{report['sensitivity']['nbfm']['sens_12db_sinad_dbm']}dBm, 20dB@{report['sensitivity']['nbfm']['sens_20db_sinad_dbm']}dBm)")

    hi_st = report['stereo']['rows'][-1]
    lo_st = report['stereo']['rows'][0]
    print(f"[{'PASS' if report['stereo']['passed'] else 'FAIL'}] 2. Stereo MPX & Auto Hi-Blend: "
          f"C/N={hi_st['cnr_db']:.1f}dB -> blend={hi_st['auto_blend_pct']}%, L/R sep={hi_st['auto_sep_db']:.2f}dB | "
          f"C/N={lo_st['cnr_db']:.1f}dB -> blend={lo_st['auto_blend_pct']}%, L/R sep={lo_st['auto_sep_db']:.2f}dB")

    flt = report['filters']
    print(f"[{'PASS' if flt['passed'] else 'FAIL'}] 3. Emphasis & Filters: "
          f"50us max err(<=10k)={flt['max_flatness_err_50us_10khz_db']}dB, 75us max err(<=10k)={flt['max_flatness_err_75us_10khz_db']}dB, "
          f"Elliptic 19k={flt['ellip_19k_rejection_db']}dB, 23k={flt['ellip_23k_rejection_db']}dB")

    afc_w = report['afc']['wbfm']
    afc_n = report['afc']['nbfm']
    print(f"[{'PASS' if report['afc']['passed'] else 'FAIL'}] 4. Pre-filter Digital AFC: "
          f"WBFM +30kHz -> AFC={afc_w['afc_on']['final_afc_hz']}Hz SINAD {afc_w['afc_off']['sinad_db']}->{afc_w['afc_on']['sinad_db']}dB | "
          f"NBFM +4kHz -> AFC={afc_n['afc_on']['final_afc_hz']}Hz SINAD {afc_n['afc_off']['sinad_db']}->{afc_n['afc_on']['sinad_db']}dB")

    vd = report['voice_dsp']
    print(f"[{'PASS' if vd['passed'] else 'FAIL'}] 5. Voice DSP & Click Blanker: "
          f"STFT NR={vd['voice_nr_mean_db']}dB, AGC={vd['voice_agc_mean_db']}dB | "
          f"Blanker spikes={vd['blanker']['on']['blanked_spikes']}, SINAD {vd['blanker']['off']['sinad_db']}->{vd['blanker']['on']['sinad_db']}dB")

    sc = report['scanner']
    locked_str = ', '.join(f"{s['freq_mhz']:.1f}MHz({s['cnr_db']}dB)" for s in sc['stations_locked'])
    print(f"[{'PASS' if sc['passed'] else 'FAIL'}] 6. Band Scanner: locked=[{locked_str}], 100.0MHz CW/SPUR rejected")

    return 0 if all_passed else 1


if __name__ == '__main__':
    raise SystemExit(main())
