"""Offline unit and integration tests for standalone PlutoSky Spectrum Analyzer & 2R2T VNA."""
from __future__ import annotations

import argparse
import ctypes
import json
import math
import os
import socket
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import numpy as np

VNA_DIR = Path(__file__).resolve().parents[1]
if str(VNA_DIR) not in sys.path:
    sys.path.insert(0, str(VNA_DIR))

import pluto_vna_sa as vna  # noqa: E402


class TestPlutoVnaSa(unittest.TestCase):
    def test_sol_3term_calibration_recovers_exact_impedances(self):
        freqs = np.linspace(100e6, 2500e6, 25)
        e00_true = 0.10 * np.exp(1j * (0.45 - 2.0 * np.pi * freqs * 2.0e-9))  # -20 dB directivity
        e11_true = 0.14 * np.exp(1j * (-0.35 + 2.0 * np.pi * freqs * 1.0e-9))
        track_true = 0.50 * np.exp(1j * (0.8 - 2.0 * np.pi * freqs * 8.0e-9))

        def observe(gamma_dut: np.ndarray) -> np.ndarray:
            return e00_true + (track_true * gamma_dut) / (1.0 - e11_true * gamma_dut)

        gs = observe(-np.ones_like(freqs))
        go = observe(np.ones_like(freqs))
        gl = observe(np.zeros_like(freqs))
        e00, e11, delta_e = vna.solve_sol_error_terms(gs, go, gl)

        for z_load in (50.0 + 0j, 25.0 + 0j, 100.0 + 0j, 50.0 - 50.0j):
            g_true = np.full_like(freqs, (z_load - 50.0) / (z_load + 50.0), dtype=np.complex128)
            g_cal = vna.apply_sol_calibration(observe(g_true), e00, e11, delta_e)
            z_cal, _, _ = vna.gamma_to_impedance(g_cal, z0=50.0)
            self.assertLess(float(np.max(np.abs(g_cal - g_true))), 1e-9)
            self.assertLess(float(np.max(np.abs(z_cal - z_load))), 1e-6)

    def test_s21_thru_isolation_calibration_and_touchstone_export(self):
        sim = vna.SimulatedInstrumentBackend(center_hz=435.0e6)
        freqs = np.linspace(400.0e6, 470.0e6, 71)
        thru = sim.raw_s21(freqs, 'thru')
        iso = sim.raw_s21(freqs, 'iso')
        raw = sim.raw_s21(freqs, 'dut')
        s21_cal = vna.apply_s21_calibration(raw, thru_cal=thru, iso_cal=iso)
        s21_ref = sim.true_s21_dut(freqs)
        self.assertLess(float(np.max(np.abs(s21_cal - s21_ref))), 1e-9)

        with tempfile.TemporaryDirectory() as tmp:
            s2p = Path(tmp) / 'bpf.s2p'
            s1p = Path(tmp) / 'ant.s1p'
            vna.write_touchstone(s2p, freqs, s21=s21_cal)
            vna.write_touchstone(s1p, freqs, s11=sim.true_s11_dut(freqs))
            lines2 = s2p.read_text(encoding='utf-8').splitlines()
            self.assertIn('Unmeasured zero placeholders for S11, S12, S22', lines2[0])
            self.assertEqual(lines2[1], '# Hz S RI R 50')
            self.assertEqual(len(lines2), 2 + len(freqs))
            self.assertEqual(len(lines2[2].split()), 9)
            lines1 = s1p.read_text(encoding='utf-8').splitlines()
            self.assertEqual(lines1[1], '# Hz S RI R 50')
            self.assertEqual(len(lines1[2].split()), 3)

            cal_file = Path(tmp) / 'cal.json'
            vna.save_calibration_file(cal_file, {'freqs_hz': freqs, 'thru': thru, 'iso': iso})
            loaded = vna.load_calibration_file(cal_file)
            self.assertTrue(np.allclose(loaded['thru'], thru))

    def test_spectrum_analyzer_real_time_and_wideband_stitched_sweep(self):
        # Single-LO real-time SA on simulated -80 dBm carrier @ 433.92 MHz
        args_rt = argparse.Namespace(
            board='rx', uri='', mode='sa', center_freq=433.92e6, span=1.0e6,
            start_freq=None, stop_freq=None, points=51, avg=1, ch_bw=200_000.0,
            rx_gain=55.0, tx_atten=30.0, cal_offset_db=1.0, scalar_rx1=False,
            cal_file='', cal_step='', touchstone_out='', json_out='',
            simulate=True, ensure_pl_bypass=False, headless=True, sweeps=1, duration=0.0,
        )
        eng_rt = vna.VnaSaEngine(args_rt)
        res_rt = eng_rt.step_once()
        self.assertAlmostEqual(res_rt['ch_pwr_dbm'], -80.0, delta=1.5)
        self.assertAlmostEqual(res_rt['peak_freq_hz'], 433.92e6, delta=5_000.0)
        self.assertGreater(res_rt['cnr_db'], 34.0)

        # Wideband stepped-LO stitch across 10 MHz span around 100.0 MHz
        args_wb = argparse.Namespace(**{**vars(args_rt), 'center_freq': 100.0e6, 'span': 10.0e6})
        eng_wb = vna.VnaSaEngine(args_wb)
        res_wb = eng_wb.step_once()
        self.assertAlmostEqual(res_wb['peak_freq_hz'], 100.0e6, delta=5_000.0)
        self.assertGreater(res_wb['freqs_hz'][-1] - res_wb['freqs_hz'][0], 9.0e6)

    def test_sa_noise_channel_power_independent_of_bin_spacing(self):
        args = argparse.Namespace(
            board='rx', uri='', mode='sa', center_freq=433.92e6, span=1.0e6,
            start_freq=None, stop_freq=None, points=51, avg=1, ch_bw=200_000.0,
            rx_gain=55.0, tx_atten=30.0, cal_offset_db=1.0, scalar_rx1=False,
            cal_file='', cal_step='', touchstone_out='', json_out='',
            simulate=True, ensure_pl_bypass=False, headless=True, sweeps=1, duration=0.0,
        )
        eng = vna.VnaSaEngine(args)
        center = 433.92e6
        levels = []
        for n in (1024, 4096):
            f = center + (np.arange(n) - n / 2.0) * (1.0e6 / n)
            bin_hz = 1.0e6 / n
            p = np.full(n, -100.0 + 10.0 * np.log10(bin_hz))
            res = eng._sa_result_from_psd(f, p, bin_hz)
            levels.append(res['noise_floor_dbm'])
        self.assertAlmostEqual(levels[0], levels[1], delta=0.5)
        self.assertAlmostEqual(levels[0], -100.0 + 10.0 * np.log10(200_000.0), delta=0.8)

    def test_sa_channel_power_and_obw_across_modulations(self):
        # 99% occupied bandwidth expectations (Hz) for 200 ksym/s RRC-0.35 PSK/QAM,
        # 52-subcarrier 18.75 kHz-spacing OFDM, 75 kHz-dev FM, BT=0.3 GMSK.
        cases = {
            'cw':    (200.0e3, (500.0, 20.0e3), 2.0e6),
            'bpsk':  (400.0e3, (180.0e3, 350.0e3), 2.0e6),
            'qpsk':  (400.0e3, (180.0e3, 350.0e3), 2.0e6),
            'qam16': (400.0e3, (180.0e3, 350.0e3), 2.0e6),
            'ofdm':  (1.5e6, (0.85e6, 1.25e6), 4.0e6),
            'fm':    (300.0e3, (120.0e3, 260.0e3), 2.0e6),
            'gmsk':  (400.0e3, (140.0e3, 330.0e3), 2.0e6),
        }
        for mod, (ch_bw, (obw_lo, obw_hi), span) in cases.items():
            with self.subTest(mod=mod):
                args = argparse.Namespace(
                    board='rx', uri='', mode='sa', center_freq=2450.0e6, span=span,
                    start_freq=None, stop_freq=None, points=51, avg=1, ch_bw=ch_bw,
                    rx_gain=35.0, tx_atten=30.0, cal_offset_db=1.0, scalar_rx1=False,
                    cal_file='', cal_step='', touchstone_out='', json_out='',
                    simulate=True, ensure_pl_bypass=False, headless=True, sweeps=1, duration=0.0,
                    sim_mod=mod, sim_snr=25.0,
                )
                eng = vna.VnaSaEngine(args)
                res = eng.step_once()
                self.assertAlmostEqual(res['ch_pwr_dbm'], -80.0, delta=1.2,
                                       msg=f'{mod}: channel power {res["ch_pwr_dbm"]:.2f} dBm')
                self.assertAlmostEqual(res['cnr_db'], 25.0, delta=2.0,
                                       msg=f'{mod}: C/N {res["cnr_db"]:.2f} dB')
                lin = 10.0 ** (res['psd_dbm'] / 10.0)
                f_all = res['freqs_hz']
                out = np.abs(f_all - 2450.0e6) > 0.6 * ch_bw
                noise_psd = np.median(lin[out]) / np.log(2.0)
                win = np.abs(f_all - 2450.0e6) <= 0.5 * ch_bw
                sig_lin = np.maximum(lin[win] - noise_psd, 0.0)
                f_win = f_all[win]
                csum = np.cumsum(sig_lin) / np.sum(sig_lin)
                lo_i = int(np.searchsorted(csum, 0.005))
                hi_i = int(np.searchsorted(csum, 0.995))
                obw = float(f_win[hi_i] - f_win[lo_i])
                self.assertGreater(obw, obw_lo, msg=f'{mod}: OBW {obw/1e3:.1f} kHz too narrow')
                self.assertLess(obw, obw_hi, msg=f'{mod}: OBW {obw/1e3:.1f} kHz too wide')
                eng.close()

    def test_sa_burst_monitor_duty_rate_simulated(self):
        args = argparse.Namespace(
            board='rx', uri='', mode='sa', center_freq=2450.0e6, span=4.0e6,
            start_freq=None, stop_freq=None, points=51, avg=1, ch_bw=1.5e6,
            rx_gain=35.0, tx_atten=30.0, cal_offset_db=1.0, scalar_rx1=False,
            cal_file='', cal_step='', touchstone_out='', json_out='',
            simulate=True, ensure_pl_bypass=False, headless=True, sweeps=1, duration=0.0,
            sim_mod='ofdm', sim_snr=25.0, sim_duty=13.5, sim_rate=40.0,
            sa_rx=1, burst_monitor=True,
        )
        eng = vna.VnaSaEngine(args)
        try:
            res = eng.step_once()
            self.assertAlmostEqual(res['burst_duty_pct'], 13.5, delta=3.0)
            self.assertAlmostEqual(res['burst_rate_hz'], 40.0, delta=5.0)
            self.assertGreater(res['burst_peak_dbm'] - res['burst_floor_dbm'], 15.0)
        finally:
            eng.close()

    def test_sa_bursty_maxhold_obw_and_channel_power(self):
        args = argparse.Namespace(
            board='rx', uri='', mode='sa', center_freq=2450.0e6, span=4.0e6,
            start_freq=None, stop_freq=None, points=51, avg=1, ch_bw=1.5e6,
            rx_gain=35.0, tx_atten=30.0, cal_offset_db=1.0, scalar_rx1=False,
            cal_file='', cal_step='', touchstone_out='', json_out='',
            simulate=True, ensure_pl_bypass=False, headless=True, sweeps=1, duration=0.0,
            sim_mod='ofdm', sim_snr=25.0, sim_duty=13.5, sim_rate=40.0,
            sa_rx=1, burst_monitor=True,
        )
        eng = vna.VnaSaEngine(args)
        try:
            for _ in range(6):
                res = eng.step_once()
            self.assertGreater(res['obw_hold_hz'], 0.80e6)
            self.assertLess(res['obw_hold_hz'], 1.25e6)
            self.assertGreater(res['ch_pwr_hold_dbm'], -84.0)
            self.assertLess(res['ch_pwr_hold_dbm'], -76.0)
            sel = np.abs(res['freqs_hz'] - 2450.0e6) <= 0.4e6
            ratio_db = 10.0 * np.log10(
                np.sum(10.0 ** (res['max_hold_dbm'][sel] / 10.0)) /
                np.sum(10.0 ** (res['avg_dbm'][sel] / 10.0))
            )
            self.assertGreater(ratio_db, 4.0, msg=f'max-hold/average in-channel ratio {ratio_db:.1f} dB')
        finally:
            eng.close()

    def test_sa_rx_channel_plumbing(self):
        self.assertEqual(vna.rx_stream_channels(False, 1), [b'voltage0', b'voltage1'])
        self.assertEqual(vna.rx_stream_channels(False, 2), [b'voltage2', b'voltage3'])
        self.assertEqual(len(vna.rx_stream_channels(True, 1)), 4)
        args = vna.build_parser().parse_args(['--simulate', '--mode', 'sa', '--sa-rx', '2'])
        eng = vna.VnaSaEngine(args)
        try:
            self.assertEqual(eng.sa_rx, 2)
        finally:
            eng.close()

    def test_marker_interp_and_readout(self):
        f = np.array([100e6, 200e6, 300e6])
        snap = {
            'freqs_hz': f,
            'max_hold_dbm': np.array([-10.0, -20.0, -30.0]),
            'psd_dbm': np.array([-12.0, -22.0, -32.0]),
        }
        self.assertAlmostEqual(vna.interp_at(f, snap['max_hold_dbm'], 150e6), -15.0)
        self.assertIsNone(vna.interp_at(f, snap['max_hold_dbm'], 50e6))
        rows = dict(vna.marker_rows('sa', snap, 150e6))
        self.assertEqual(rows['MaxHold'], '-15.0 dBm')
        self.assertEqual(rows['Live'], '-17.0 dBm')

        g = np.array([0 + 0j, 0.5 + 0.5j, 1 + 0j])
        snap11 = {
            'freqs_hz': f,
            's11': g,
            'mag_db': np.array([-20.0, -10.0, -6.0]),
            'vswr': np.array([2.0, 1.5, 1.2]),
        }
        gi = vna.interp_at(f, g, 150e6)
        self.assertAlmostEqual(gi.real, 0.25)
        self.assertAlmostEqual(gi.imag, 0.25)
        rows11 = dict(vna.marker_rows('s11', snap11, 150e6))
        self.assertIn('Return loss', rows11)
        self.assertIn('Z', rows11)

    def test_marker_model_delta(self):
        m = vna.MarkerModel()
        m.ensure('sa', 100e6)
        m.set_hz('sa', 0, 100e6)
        m.set_hz('sa', 1, 120e6)
        m.state('sa')['delta'] = True
        snap = {
            'freqs_hz': np.array([100e6, 120e6]),
            'max_hold_dbm': np.array([-20.0, -10.0]),
            'psd_dbm': np.array([-21.0, -11.0]),
        }
        rows = dict(m.delta('sa', snap))
        self.assertAlmostEqual(float(rows['Delta f'].split()[0]), 20.0)
        self.assertAlmostEqual(float(rows['Delta level'].split()[0]), 10.0)
        self.assertEqual(len(m.widgets('sa')), 2)

    def test_chart_registry_and_defaults(self):
        for mode, layout in vna.DEFAULT_LAYOUTS.items():
            self.assertTrue(layout)
            for cid in layout:
                self.assertIn(cid, vna.CHARTS[mode])
                self.assertIn(vna.CHARTS[mode][cid]['kind'], ('curve', 'waterfall', 'smith'))
        self.assertEqual(vna.DEFAULT_LAYOUTS['sa'], ['spectrum', 'waterfall'])

    def test_memory_settings_and_jsonable(self):
        s = vna.MemorySettings()
        s.setValue('layout/sa', ['spectrum', 'waterfall'])
        s.setValue('display/line_width', 2.0)
        self.assertEqual(s.value('layout/sa'), ['spectrum', 'waterfall'])
        self.assertAlmostEqual(s.value('display/line_width'), 2.0)
        snap = {'freqs_hz': np.array([1.0, 2.0]), 's11': np.array([1 + 2j, 3 + 4j]), 'peak': 1.5}
        out = vna.snap_to_jsonable(snap)
        self.assertEqual(out['freqs_hz'], [1.0, 2.0])
        self.assertEqual(out['s11'], [[1.0, 2.0], [3.0, 4.0]])
        self.assertEqual(out['peak'], 1.5)

    def test_ref_store_set_clear(self):
        ref = vna.RefStore()
        snap = {
            'freqs_hz': np.array([1.0, 2.0]),
            'psd_dbm': np.array([-10.0, -20.0]),
            'max_hold_dbm': np.array([-9.0, -19.0]),
        }
        self.assertTrue(ref.set_from_snapshot('sa', snap))
        self.assertIn('psd_dbm', ref.get('sa')['series'])
        ref.clear('sa')
        self.assertIsNone(ref.get('sa'))

    def test_mode_help_and_warning_logic(self):
        self.assertEqual(set(vna.MODE_HELP), {'sa', 's21', 's11'})
        self.assertTrue(vna.engine_cal_ready('sa', {}))
        self.assertFalse(vna.engine_cal_ready('s21', {}))
        self.assertTrue(vna.engine_cal_ready('s21', {'thru': 1}))
        self.assertFalse(vna.engine_cal_ready('s11', {'short': 1}))
        self.assertTrue(vna.engine_cal_ready('s11', {'short': 1, 'open': 1, 'load': 1}))
        self.assertIn('S21 is uncalibrated', vna.mode_warning('s21', False))
        self.assertEqual(vna.mode_warning('s21', True), '')
        self.assertEqual(vna.mode_warning('s21', False, loopback=True), '')
        self.assertIn('S11 is uncalibrated', vna.mode_warning('s11', False))
        self.assertEqual(vna.mode_warning('sa', False), '')

    def test_spectrum_measurement_helpers(self):
        f = np.linspace(999.5e6, 1000.5e6, 2001)
        y = np.full(f.size, -100.0)
        y += 60.0 * np.exp(-0.5 * ((f - 1000.0e6) / 5e3) ** 2)
        y += 20.0 * np.exp(-0.5 * ((f - 1000.2e6) / 5e3) ** 2)
        self.assertAlmostEqual(float(f[int(np.argmax(y))]), 1000.0e6, delta=2e3)
        self.assertAlmostEqual(vna.marker_search(f, y, 1000.05e6, 'max', 'right'), 1000.2e6, delta=5e3)
        self.assertAlmostEqual(vna.marker_search(f, y, 1000.05e6, 'max', 'left'), 1000.0e6, delta=5e3)
        nm = vna.noise_marker_dbmhz(f, y, 1000.45e6, 879.0)
        self.assertIsNotNone(nm)
        self.assertLess(nm, -100.0)
        spurs = vna.find_spurs(f, y, float(y.max()), min_dbc=50.0)
        self.assertTrue(any(abs(s['freq_hz'] - 1000.2e6) < 5e3 for s in spurs))
        self.assertFalse(any(abs(s['freq_hz'] - 1000.0e6) < 5e3 for s in spurs))
        rows, thd = vna.harmonic_rows(1e9, [(1, 1e9, -40.0), (2, 2e9, -80.0), (3, 3e9, -90.0)])
        self.assertAlmostEqual(rows[1]['dbc'], -40.0)
        self.assertIsNotNone(thd)

        f2 = np.linspace(998e6, 1002e6, 4001)
        y2 = np.full(f2.size, -100.0)
        y2 += 40.0 * np.exp(-0.5 * ((f2 - 1000.0e6) / 150e3) ** 8)
        bw = vna.bandwidth_at_dbc(f2, y2, dbc=3.0)
        self.assertGreater(bw['width_hz'], 200e3)
        self.assertLess(bw['width_hz'], 400e3)
        ac = vna.acpr(f2, y2, ch_bw=300e3, center=1000.0e6)
        self.assertIsNotNone(ac)
        self.assertLess(ac['acpr_db'], 0.0)
        sn = vna.snr_db(f2, y2, ch_bw=400e3, center=1000.0e6)
        self.assertIsNotNone(sn)
        self.assertGreater(sn, 0.0)
        lim = vna.eval_limit_line(f2, y2, [(998e6, -65.0), (1002e6, -65.0)])
        self.assertFalse(lim['pass'])

        self.assertAlmostEqual(vna.dbm_to_unit(0.0, 'dBm'), 0.0)
        self.assertAlmostEqual(vna.dbm_to_unit(0.0, 'dBmV'), 20 * math.log10(math.sqrt(1e-3 * 50) * 1e3), places=6)
        self.assertEqual(vna.unit_label('dBuV'), 'dB\u00b5V')

    def test_trigger_pulse_and_limit_helpers(self):
        fs = 2.4e6
        period, width = 0.1, 0.01
        n = int(fs * 1.0)
        t = np.arange(n) / fs
        env = np.where((t % period) < width, -30.0, -90.0)
        m = vna.pulse_metrics(t, env)
        self.assertAlmostEqual(m['pulse_width_s'], width, delta=0.001)
        self.assertAlmostEqual(m['period_s'], period, delta=0.001)
        self.assertAlmostEqual(m['duty_pct'], 10.0, delta=1.0)
        self.assertGreaterEqual(len(vna.detect_edges(env, -60.0, 'rise', 2.0)), 9)
        lim = vna.eval_limit_line([1.0, 2.0, 3.0], [-10.0, -20.0, -30.0], [(1.0, -5.0), (3.0, -5.0)])
        self.assertTrue(lim['pass'])

    def test_detector_and_smoothing_helpers(self):
        f1 = np.array([-80.0, -70.0, -60.0])
        f2 = np.array([-60.0, -80.0, -70.0])
        peak = vna.combine_detector([f1, f2], 'peak')
        self.assertAlmostEqual(peak[0], -60.0)
        avg = vna.combine_detector([f1, f2], 'avg')
        self.assertAlmostEqual(avg[0], 10 * math.log10((10 ** -8.0 + 10 ** -6.0) / 2), places=6)
        self.assertAlmostEqual(vna.combine_detector([f1, f2], 'sample')[0], -60.0)
        v = np.array([0.0, 0.0, 0.0, 10.0, 0.0, 0.0, 0.0])
        sm = vna.smooth_trace(v, 3)
        self.assertEqual(len(sm), len(v))
        self.assertLess(sm[3], 10.0)
        self.assertGreater(sm[3], 0.0)

    def test_tx_waveform_helpers(self):
        fs = 2.4e6
        n = int(fs * 0.01)
        w = vna.build_tx_waveform('cw', n, fs)
        self.assertLessEqual(float(np.max(np.abs(w))), 0.71)
        f = np.fft.fftshift(np.fft.fftfreq(n, 1.0 / fs))
        spec = np.abs(np.fft.fftshift(np.fft.fft(w)))
        self.assertAlmostEqual(float(f[int(np.argmax(spec))]), 100e3, delta=fs / n * 1.1)
        w2 = vna.build_tx_waveform('two-tone', n, fs, spacing=50e3)
        spec2 = np.abs(np.fft.fftshift(np.fft.fft(w2)))
        peaks = f[spec2 > 0.4 * spec2.max()]
        self.assertTrue(np.any(np.abs(peaks - 75e3) < 2e3))
        self.assertTrue(np.any(np.abs(peaks - 125e3) < 2e3))
        wp = vna.build_tx_waveform('pulse', n, fs, pulse_period=0.01, pulse_width=0.002)
        self.assertAlmostEqual(float(np.mean(np.abs(wp) > 1e-6)), 0.2, delta=0.03)

    def test_engine_fft_size_traces_and_zero_span(self):
        base = dict(
            board='rx', uri='', mode='sa', center_freq=2450.0e6, span=1.0e6,
            start_freq=None, stop_freq=None, points=51, avg=1, ch_bw=200e3,
            rx_gain=35.0, tx_atten=30.0, cal_offset_db=1.0, scalar_rx1=False,
            cal_file='', cal_step='', touchstone_out='', json_out='',
            simulate=True, ensure_pl_bypass=False, headless=True, sweeps=1, duration=0.0,
            sim_mod='cw', sim_snr=25.0, sim_duty=100.0, sim_rate=40.0,
            sa_rx=1, burst_monitor=False, fft_size=8192, max_decay=0.0,
            zero_span=False, trig_level=None, trig_edge='rise', unit='dBm',
        )
        eng = vna.VnaSaEngine(argparse.Namespace(**base))
        try:
            res = eng.step_once()
            self.assertAlmostEqual(res['rbw_hz'], 2.4e6 / 8192 * 1.5, places=1)
            self.assertIn('min_hold_dbm', res)
            self.assertIn('acpr_db', res)
            self.assertIn('bw3db_hz', res)
            self.assertIn('spurs', res)
        finally:
            eng.close()

        base.update(zero_span=True, sim_duty=10.0, sim_rate=10.0)
        eng = vna.VnaSaEngine(argparse.Namespace(**base))
        try:
            res = eng.step_once()
            self.assertTrue(res.get('zero_span'))
            self.assertIn('pulse', res)
            self.assertGreater(len(res['time_s']), 10)
            self.assertIsNotNone(res['pulse']['duty_pct'])
        finally:
            eng.close()

    def test_pl_frame_pack_parse_roundtrip(self):
        bins = np.linspace(-100.0, -40.0, 256)
        payload = vna.pack_pl_frame(7, bins, 30_720_000, 15_000.0, 2_495_000_000, 24_000_000,
                                    detector='peak', peak_bin=100, peak_level_db=-41.5, trigger_ts=1234, drops=2)
        frame = vna.parse_pl_frame(payload)
        self.assertIsNotNone(frame)
        self.assertEqual(frame['seq'], 7)
        self.assertEqual(frame['detector'], 'peak')
        self.assertEqual(frame['peak_bin'], 100)
        self.assertAlmostEqual(frame['peak_level_db'], -41.5)
        self.assertAlmostEqual(frame['center_hz'], 2_495_000_000.0)
        self.assertAlmostEqual(frame['freqs_hz'][0], 2_495_000_000.0 - 128 * 15_000.0)
        self.assertLess(float(np.max(np.abs(frame['psd_dbfs'] - bins))), 0.006)
        self.assertIsNone(vna.parse_pl_frame(payload[:-1]))
        self.assertIsNone(vna.parse_pl_frame(b'garbage' * 10))
        corrupt = bytearray(payload)
        corrupt[80] ^= 0xFF
        self.assertIsNone(vna.parse_pl_frame(bytes(corrupt)))

    def test_pl_spectrum_reader_udp_and_resync(self):
        srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        srv.bind(('127.0.0.1', 0))
        srv.settimeout(2.0)
        reader = vna.PlSpectrumReader('127.0.0.1', srv.getsockname()[1], timeout=1.0)
        try:
            sub, client = srv.recvfrom(64)
            self.assertEqual(sub, b'SAFFSUB')
            srv.sendto(b'not-a-frame', client)
            bins = np.full(64, -90.0)
            srv.sendto(vna.pack_pl_frame(10, bins, 2_400_000, 5_000.0, 1_000_000_000, 320_000), client)
            srv.sendto(vna.pack_pl_frame(11, bins, 2_400_000, 5_000.0, 1_000_000_000, 320_000), client)
            f1 = reader.read_frame()
            self.assertIsNotNone(f1)
            self.assertEqual(f1['seq'], 10)
            self.assertGreaterEqual(reader.drops, 1)
            f2 = reader.read_frame()
            self.assertIsNotNone(f2)
            self.assertEqual(f2['seq'], 11)
            srv.sendto(vna.pack_pl_frame(14, bins, 2_400_000, 5_000.0, 1_000_000_000, 320_000), client)
            f3 = reader.read_frame()
            self.assertIsNotNone(f3)
            self.assertEqual(f3['seq'], 14)
            self.assertGreaterEqual(reader.drops, 3)
        finally:
            reader.close()
            srv.close()

    def test_pl_reader_configure_sends_cmd(self):
        srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        srv.bind(('127.0.0.1', 0))
        srv.settimeout(2.0)
        reader = vna.PlSpectrumReader('127.0.0.1', srv.getsockname()[1], timeout=1.0)
        try:
            sub, client = srv.recvfrom(64)
            self.assertEqual(sub, b'SAFFSUB')
            reader.configure(2_450_000_000, 1_000_000, 4, 61_440_000)
            msg, _ = srv.recvfrom(128)
            self.assertEqual(msg, b'SAFFCFG 2450000000 1000000 4 61440000')
        finally:
            reader.close()
            srv.close()

    def test_pl_cal_file_interpolation(self):
        cal = vna.load_pl_cal(str(Path(__file__).resolve().parent / 'missing.json'))
        self.assertIsNone(cal)
        with tempfile.TemporaryDirectory() as tmp:
            pth = Path(tmp) / 'pl_cal.json'
            pth.write_text(json.dumps({'freqs_hz': [1e9, 2e9], 'offset_db': [0.0, 2.0]}), encoding='utf-8')
            cal = vna.load_pl_cal(str(pth))
            self.assertIsNotNone(cal)
            out = vna.apply_pl_cal([1.0e9, 1.5e9, 2.0e9], [-10.0, -10.0, -10.0], cal)
            self.assertAlmostEqual(float(out[0]), -10.0, places=5)
            self.assertAlmostEqual(float(out[1]), -9.0, places=5)
            self.assertAlmostEqual(float(out[2]), -8.0, places=5)

    def test_pl_zerospan_frame_roundtrip(self):
        bins = np.array([-30.0, -29.5, -120.0, -31.0] * 8)
        payload = vna.pack_pl_frame(77, bins, 960_000, 15_000.0, 1_000_000_000, 0,
                                    flags=1, time_step_ns=66_667)
        fr = vna.parse_pl_frame(payload)
        self.assertIsNotNone(fr)
        self.assertTrue(fr['zero_span'])
        self.assertEqual(fr['time_step_ns'], 66_667)
        self.assertAlmostEqual(fr['time_step_s'], 66_667e-9, places=12)
        self.assertAlmostEqual(fr['sample_rate_hz'], 15_000.0, places=3)
        self.assertEqual(len(fr['times_s']), 32)
        self.assertAlmostEqual(float(fr['times_s'][1] - fr['times_s'][0]), 66_667e-9, places=12)
        self.assertIsNone(fr['trigger_time_s'])
        fr_trig = vna.parse_pl_frame(vna.pack_pl_frame(
            79, bins, 960_000, 15_000.0, 1_000_000_000, 0,
            flags=1, trigger_ts=777_700, time_step_ns=66_667))
        self.assertAlmostEqual(fr_trig['trigger_time_s'], 777_700e-9, places=12)
        bins8k = np.full(8192, -80.5)
        fr8k = vna.parse_pl_frame(vna.pack_pl_frame(80, bins8k, 960_000, 117.1875, 1e9, 960_000))
        self.assertEqual(fr8k['n_fft'], 8192)
        self.assertEqual(len(fr8k['psd_dbfs']), 8192)
        self.assertAlmostEqual(float(fr8k['rbw_hz']), 117.1875, places=3)
        normal = vna.parse_pl_frame(vna.pack_pl_frame(78, bins, 960_000, 234.375, 1e9, 960_000))
        self.assertFalse(normal['zero_span'])
        self.assertGreater(float(normal['freqs_hz'][1] - normal['freqs_hz'][0]), 0.0)

    def test_pl_zerospan_pulse_analysis(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location('pl_zs', str(VNA_DIR / 'tools' / 'pl_zerospan.py'))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        step = 66_667e-9
        t = np.arange(4096) * step
        p = np.full(4096, -90.0)
        p[(t >= 0.010) & (t < 0.020)] = -30.0
        p[(t >= 0.110) & (t < 0.120)] = -30.0
        res = mod.analyze_pulses(t, p, 10.0)
        self.assertEqual(res['pulses'], 2)
        self.assertAlmostEqual(res['width_ms'], 10.0, delta=0.2)
        self.assertAlmostEqual(res['period_ms'], 100.0, delta=0.2)
        self.assertAlmostEqual(res['duty_pct'], 100.0 * 0.02 / 0.27306, delta=1.0)

    def test_pl_reader_hold_cmds(self):
        srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        srv.bind(('127.0.0.1', 0))
        srv.settimeout(2.0)
        reader = vna.PlSpectrumReader('127.0.0.1', srv.getsockname()[1], timeout=1.0)
        try:
            sub, _ = srv.recvfrom(64)
            self.assertEqual(sub, b'SAFFSUB')
            reader.set_hold(True)
            msg, _ = srv.recvfrom(64)
            self.assertEqual(msg, b'SAFFHOLD 1')
            reader.set_hold(False)
            msg, _ = srv.recvfrom(64)
            self.assertEqual(msg, b'SAFFHOLD 0')
            reader.clear_hold()
            msg, _ = srv.recvfrom(64)
            self.assertEqual(msg, b'SAFFHCLR')
            reader.set_zerospan(True, 6)
            msg, _ = srv.recvfrom(64)
            self.assertEqual(msg, b'SAFFZS 1 6')
            reader.set_zerospan(False)
            msg, _ = srv.recvfrom(64)
            self.assertEqual(msg, b'SAFFZS 0 6')
            reader.set_trigger(True, 'rise', -50.0)
            msg, _ = srv.recvfrom(64)
            self.assertEqual(msg, b'SAFFTRIG 1 0 -5000')
            reader.set_trigger(True, 'fall', -30.5)
            msg, _ = srv.recvfrom(64)
            self.assertEqual(msg, b'SAFFTRIG 1 1 -3050')
            reader.set_trigger(False)
            msg, _ = srv.recvfrom(64)
            self.assertEqual(msg, b'SAFFTRIG 0 0 -5000')
        finally:
            reader.close()
            srv.close()

    def test_cli_sim_burst_metrics(self):
        script = str(VNA_DIR / 'pluto_vna_sa.py')
        with tempfile.TemporaryDirectory() as tmp:
            js_path = Path(tmp) / 'burst.json'
            cmd = [
                sys.executable, script,
                '--simulate', '--mode', 'sa', '--sim-mod', 'ofdm', '--sim-snr', '25',
                '--sim-duty', '13.5', '--sim-rate', '40', '--burst-monitor',
                '--center-freq', '2450e6', '--span', '4e6', '--ch-bw', '1.5e6',
                '--headless', '--sweeps', '2', '--json-out', str(js_path),
            ]
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=30, check=True)
            self.assertIn('obw=', res.stdout)
            self.assertIn('burst=', res.stdout)
            data = json.loads(js_path.read_text(encoding='utf-8'))
            self.assertIn('obw_hold_hz', data)
            self.assertGreaterEqual(data['burst_duty_pct'], 10.0)
            self.assertLessEqual(data['burst_duty_pct'], 17.0)
            self.assertAlmostEqual(data['burst_rate_hz'], 40.0, delta=5.0)

    def test_cli_headless_and_offscreen_gui_all_modes(self):
        script = str(VNA_DIR / 'pluto_vna_sa.py')
        with tempfile.TemporaryDirectory() as tmp:
            for mode in ('sa', 's21', 's11'):
                ext = '.s1p' if mode == 's11' else '.s2p'
                ts_path = Path(tmp) / f'out_{mode}{ext}'
                js_path = Path(tmp) / f'out_{mode}.json'
                cmd = [
                    sys.executable, script,
                    '--simulate', '--mode', mode, '--headless', '--sweeps', '1',
                    '--center-freq', '435e6', '--json-out', str(js_path),
                ]
                if mode in ('s21', 's11'):
                    cmd += ['--touchstone-out', str(ts_path)]
                res = subprocess.run(cmd, capture_output=True, text=True, timeout=15, check=True)
                self.assertIn(f'[{mode}]', res.stdout)
                self.assertTrue(js_path.is_file())
                if mode in ('s21', 's11'):
                    self.assertTrue(ts_path.is_file())

            env = os.environ.copy()
            env['QT_QPA_PLATFORM'] = 'offscreen'
            env['VNA_SA_NO_SETTINGS'] = '1'
            for mode in ('sa', 's21', 's11'):
                subprocess.run(
                    [sys.executable, script, '--simulate', '--mode', mode, '--duration', '0.25', '--no-settings'],
                    env=env, capture_output=True, text=True, timeout=15, check=True,
                )

    def test_qt_platform_autodiscovery_with_preset_platform(self):
        with tempfile.TemporaryDirectory() as tmp:
            xdg = Path(tmp) / 'runtime'
            xdg.mkdir()
            sock_path = xdg / 'wayland-1'
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                srv.bind(str(sock_path))
                clean_env = {
                    'XDG_RUNTIME_DIR': str(xdg),
                    'PATH': os.environ.get('PATH', ''),
                    'QT_QPA_PLATFORM': 'wayland;xcb',
                }
                with mock.patch.dict(os.environ, clean_env, clear=True):
                    vna._auto_configure_qt_platform()
                    self.assertEqual(os.environ.get('WAYLAND_DISPLAY'), 'wayland-1')
                    self.assertEqual(os.environ.get('QT_QPA_PLATFORM'), 'wayland;xcb')
            finally:
                srv.close()

    def test_qt_platform_socket_autodiscovery_without_display_env(self):
        with tempfile.TemporaryDirectory() as tmp:
            xdg = Path(tmp) / 'runtime'
            xdg.mkdir()
            (xdg / 'wayland-1.lock').write_text('', encoding='utf-8')
            (xdg / 'other-wayland-1.sock').write_text('', encoding='utf-8')
            sock_path = xdg / 'wayland-1'
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                srv.bind(str(sock_path))
                clean_env = {'XDG_RUNTIME_DIR': str(xdg), 'PATH': os.environ.get('PATH', '')}
                with mock.patch.dict(os.environ, clean_env, clear=True):
                    vna._auto_configure_qt_platform()
                    self.assertEqual(os.environ.get('WAYLAND_DISPLAY'), 'wayland-1')
                    self.assertEqual(os.environ.get('QT_QPA_PLATFORM'), 'wayland')
            finally:
                srv.close()

    def test_passive_sa_mode_skips_ad9361_phy_writes(self):
        args = vna.build_parser().parse_args(['--mode', 'sa', '--passive', '--span', '2.5e6'])
        self.assertTrue(args.passive)

        bad_args = vna.build_parser().parse_args(['--mode', 's21', '--passive'])
        with self.assertRaises(ValueError):
            vna.VnaSaEngine(bad_args)

        attr_values = {
            b'sampling_frequency': b'2500000\n',
            b'frequency': b'920000000\n',
            b'hardwaregain': b'55.000000 dB\n',
        }
        fake_lib = mock.MagicMock()
        fake_lib.iio_create_context_from_uri.return_value = 1
        fake_lib.iio_context_find_device.side_effect = lambda _ctx, name: 10 if name == b'ad9361-phy' else 20
        fake_lib.iio_device_find_channel.side_effect = lambda _dev, name, _out: int.from_bytes(name[:4], 'little')
        fake_lib.iio_device_create_buffer.return_value = 30
        fake_lib.iio_buffer_refill.return_value = 4096 * 4
        fake_lib.iio_buffer_start.return_value = 0

        def fake_read(_ch, attr, buf, _sz):
            val = attr_values.get(attr, b'')
            ctypes.memmove(buf, val, len(val))
            return len(val)

        fake_lib.iio_channel_attr_read.side_effect = fake_read
        fake_iio = types.SimpleNamespace(lib=fake_lib)

        with mock.patch.object(vna, 'get_libiio', return_value=fake_iio), \
             mock.patch.object(vna.ctypes, 'string_at', return_value=b'\x00' * (4096 * 4)):
            eng = vna.VnaSaEngine(args)
            try:
                self.assertEqual(eng.center_hz, 920_000_000.0)
                self.assertEqual(eng.rx_gain_db, 55.0)
                self.assertEqual(eng._sa_sample_rate(), 2_500_000.0)
                self.assertEqual(eng.span_hz, 2_500_000.0)
                fake_lib.iio_channel_attr_write.assert_not_called()
                fake_lib.iio_channel_attr_write_longlong.assert_not_called()
                fake_lib.iio_channel_attr_write_double.assert_not_called()
                fake_lib.iio_channel_attr_write_bool.assert_not_called()
                eng.dev.set_rx_lo(1e9)
                eng.dev.set_rx_gain(10.0)
                eng.dev.set_tx_atten(10.0)
                fake_lib.iio_channel_attr_write.assert_not_called()
                fake_lib.iio_channel_attr_write_longlong.assert_not_called()
                fake_lib.iio_channel_attr_write_double.assert_not_called()
                snap = eng.measure_sa_sweep()
                self.assertEqual(snap['mode'], 'sa')
                self.assertAlmostEqual(snap['rbw_hz'], 2_500_000.0 / 4096.0 * 1.5, places=3)
            finally:
                eng.close()


if __name__ == '__main__':
    unittest.main()
