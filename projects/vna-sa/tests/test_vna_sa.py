"""Offline unit and integration tests for standalone PlutoSky Spectrum Analyzer & 2R2T VNA."""
from __future__ import annotations

import argparse
import os
import socket
import subprocess
import sys
import tempfile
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
            for mode in ('sa', 's21', 's11'):
                subprocess.run(
                    [sys.executable, script, '--simulate', '--mode', mode, '--duration', '0.25'],
                    env=env, capture_output=True, text=True, timeout=15, check=True,
                )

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


if __name__ == '__main__':
    unittest.main()
