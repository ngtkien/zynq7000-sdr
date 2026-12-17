"""Offline unit and integration tests for PlutoSky FM Radio TX/RX and -80 dBm SINAD."""
from __future__ import annotations

import json
import math
import os
import shutil
import signal as py_signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

import numpy as np
from scipy import signal

FM_DIR = Path(__file__).resolve().parents[1]
if str(FM_DIR) not in sys.path:
    sys.path.insert(0, str(FM_DIR))

import fm_radio_common as fmc  # noqa: E402


class TestFmRadioDspAndMeasurement(unittest.TestCase):
    def test_pre_deemphasis_flat_roundtrip(self):
        fs = float(fmc.AUDIO_SAMPLE_RATE)
        n = 48_000
        t = np.arange(n, dtype=np.float64) / fs
        for tau in (50e-6, 75e-6):
            pre_sos = fmc._design_emphasis_sos(tau, fs, pre=True)
            de_sos = fmc._design_emphasis_sos(tau, fs, pre=False)
            for f_hz in (100.0, 1000.0, 5000.0, 15000.0):
                x = np.sin(2.0 * np.pi * f_hz * t)
                y = signal.sosfilt(de_sos, signal.sosfilt(pre_sos, x))
                gain_db = 20.0 * math.log10(
                    float(np.sqrt(np.mean(y[n // 2:] ** 2))) / float(np.sqrt(np.mean(x[n // 2:] ** 2)))
                )
                self.assertLess(abs(gain_db), 0.15, f'tau={tau}, f={f_hz}: gain_db={gain_db:.3f}')

    def test_wbfm_mono_1khz_tone_high_sinad(self):
        mod = fmc.FmModulator(mode='wbfm', stereo=False, deemph_s=50e-6, lo_offset_hz=250_000.0)
        demod = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, deemph_s=50e-6, lo_offset_hz=250_000.0, squelch_cnr_db=-100.0)
        sinad = fmc.AudioSinadAnalyzer(band_hz=(50.0, 15_000.0))

        dev_scale = 22_500.0 / 75_000.0
        t_idx = np.arange(960, dtype=np.float64)
        metas = []
        for blk in range(18):
            t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
            tone = np.sin(2.0 * np.pi * 1000.0 * t).astype(np.float32)
            iq, _ = mod.modulate_block(np.column_stack([tone, tone]), dev_scale=dev_scale)
            aud, meta = demod.demodulate_block(iq, rx_gain_db=40.0)
            if blk >= 5:
                sinad.push(aud)
                metas.append(meta)

        m = sinad.measure(1000.0)
        self.assertTrue(m['ready'])
        self.assertGreater(m['sinad_db'], 38.0)
        self.assertLess(m['thd_pct'], 1.5)
        avg_pk_dev = float(np.mean([x['peak_dev_khz'] for x in metas]))
        self.assertAlmostEqual(avg_pk_dev, 22.5, delta=1.5)

    def test_wbfm_stereo_mpx_pilot_lock_and_channel_separation(self):
        for active in ('L', 'R'):
            mod = fmc.FmModulator(mode='wbfm', stereo=True, deemph_s=50e-6)
            demod = fmc.FmDemodulator(mode='wbfm', stereo_enabled=True, deemph_s=50e-6, squelch_cnr_db=-100.0)
            t_idx = np.arange(960, dtype=np.float64)
            tail_aud = []
            last_meta = {}
            for blk in range(25):
                t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
                tone = (0.7 * np.sin(2.0 * np.pi * 1000.0 * t)).astype(np.float32)
                zeros = np.zeros_like(tone)
                pair = np.column_stack([tone, zeros]) if active == 'L' else np.column_stack([zeros, tone])
                iq, _ = mod.modulate_block(pair, dev_scale=1.0)
                aud, last_meta = demod.demodulate_block(iq, rx_gain_db=40.0)
                if blk >= 15:
                    tail_aud.append(aud)

            self.assertTrue(last_meta['stereo_locked'], f'pilot_db={last_meta.get("pilot_db")}')
            cat = np.concatenate(tail_aud, axis=0)
            l_rms = float(np.sqrt(np.mean(cat[:, 0] ** 2)))
            r_rms = float(np.sqrt(np.mean(cat[:, 1] ** 2)))
            sep_db = 20.0 * math.log10(max(l_rms, 1e-9) / max(r_rms, 1e-9))
            if active == 'L':
                self.assertGreater(sep_db, 25.0, f'L/R separation too low: {sep_db:.2f} dB')
            else:
                self.assertLess(sep_db, -25.0, f'R/L separation too low: {-sep_db:.2f} dB')

    def test_nbfm_1khz_tone_and_squelch(self):
        mod = fmc.FmModulator(mode='nbfm', stereo=False, deemph_s=0.0)
        demod = fmc.FmDemodulator(mode='nbfm', stereo_enabled=False, deemph_s=0.0, squelch_cnr_db=6.0)
        sinad = fmc.AudioSinadAnalyzer(band_hz=(300.0, 3_400.0))

        dev_scale = 3_000.0 / 5_000.0
        t_idx = np.arange(960, dtype=np.float64)
        for blk in range(18):
            t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
            tone = np.sin(2.0 * np.pi * 1000.0 * t).astype(np.float32)
            iq, _ = mod.modulate_block(np.column_stack([tone, tone]), dev_scale=dev_scale)
            aud, _ = demod.demodulate_block(iq, rx_gain_db=40.0)
            if blk >= 5:
                sinad.push(aud)

        m = sinad.measure(1000.0)
        self.assertGreater(m['sinad_db'], 32.0)

        # Feed 2 brief noise blocks (< 120 ms hang time): squelch must hold open to avoid cutting Stage S4 audio
        rng = np.random.default_rng(7)
        for _ in range(2):
            noise_iq = (1e-4 * (rng.standard_normal(48_000) + 1j * rng.standard_normal(48_000))).astype(np.complex64)
            _, dip_meta = demod.demodulate_block(noise_iq, rx_gain_db=55.0)
        self.assertTrue(dip_meta['squelch_open'])

        # Sustained noise (>= 120 ms) mutes audio cleanly
        muted_aud = None
        last_meta = {}
        for _ in range(8):
            noise_iq = (1e-4 * (rng.standard_normal(48_000) + 1j * rng.standard_normal(48_000))).astype(np.complex64)
            muted_aud, last_meta = demod.demodulate_block(noise_iq, rx_gain_db=55.0)
        self.assertFalse(last_meta['squelch_open'])
        self.assertLess(float(np.sqrt(np.mean(muted_aud[240:] ** 2))), 1e-4)

    def test_minus_80_dbm_simulated_channel_power_cnr_and_sinad(self):
        def run_level(target_dbm: float) -> tuple[float, float, float]:
            mod = fmc.FmModulator(mode='wbfm', stereo=False, deemph_s=50e-6, lo_offset_hz=250_000.0)
            chan = fmc.SimulatedFmChannel(
                target_dbm=target_dbm,
                rx_gain_db=55.0,
                cal_offset_db=1.0,
                nf_db=4.0,
                cfo_hz=1200.0,
                dc_offset_dbfs=-35.0,
                quantize_12bit=True,
                seed=42,
            )
            demod = fmc.FmDemodulator(
                mode='wbfm',
                stereo_enabled=False,
                deemph_s=50e-6,
                lo_offset_hz=250_000.0,
                squelch_cnr_db=-100.0,
            )
            sinad = fmc.AudioSinadAnalyzer(band_hz=(50.0, 15_000.0))
            dev_scale = 22_500.0 / 75_000.0
            t_idx = np.arange(960, dtype=np.float64)
            pwrs, cnrs = [], []
            for blk in range(18):
                t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
                tone = np.sin(2.0 * np.pi * 1000.0 * t).astype(np.float32)
                iq_tx, _ = mod.modulate_block(np.column_stack([tone, tone]), dev_scale=dev_scale)
                iq_rx = chan.apply(iq_tx)
                aud, meta = demod.demodulate_block(iq_rx, rx_gain_db=55.0, cal_offset_db=1.0)
                if blk >= 6:
                    sinad.push(aud)
                    pwrs.append(meta['est_rf_power_dbm'])
                    cnrs.append(meta['cnr_db'])
            return float(np.mean(pwrs)), float(np.mean(cnrs)), float(sinad.measure(1000.0)['sinad_db'])

        pwr_80, cnr_80, sinad_80 = run_level(-80.0)
        self.assertAlmostEqual(pwr_80, -80.0, delta=1.5)
        self.assertAlmostEqual(cnr_80, 37.0, delta=2.5)
        self.assertGreater(sinad_80, 30.0)

        _, cnr_weak, sinad_weak = run_level(-112.0)
        self.assertLess(cnr_weak, cnr_80 - 20.0)
        self.assertLess(sinad_weak, sinad_80 - 15.0)

    def test_udp_ethernet_audio_streaming_roundtrip(self):
        for fmt in ('raw', 'fmau'):
            rx = fmc.UdpAudioReceiver('127.0.0.1', 0)
            tx = fmc.UdpAudioSender('127.0.0.1', rx.bound_port, fmt=fmt, chunk_frames=240)
            try:
                t = np.arange(960, dtype=np.float64) / float(fmc.AUDIO_SAMPLE_RATE)
                ref = np.column_stack([
                    0.5 * np.sin(2.0 * np.pi * 1000.0 * t),
                    0.5 * np.cos(2.0 * np.pi * 500.0 * t),
                ]).astype(np.float32)
                tx.send_audio(ref)
                deadline = time.monotonic() + 2.0
                got_chunks = []
                total = 0
                while total < 960 and time.monotonic() < deadline:
                    blk = rx.read(960 - total)
                    if np.any(blk != 0):
                        got_chunks.append(blk)
                    time.sleep(0.01)
                    if rx.packets_received >= 4 and not got_chunks:
                        got_chunks.append(rx.read(960))
                    total = sum(len(c) for c in got_chunks)
                self.assertEqual(tx.packets_sent, 4)
                self.assertGreaterEqual(rx.packets_received, 4)
            finally:
                tx.close()
                rx.close()

    def test_cli_headless_and_offscreen_gui_smoke(self):
        with tempfile.TemporaryDirectory() as tmp:
            metrics_path = Path(tmp) / 'rx_metrics.jsonl'
            wav_path = Path(tmp) / 'rx_out.wav'
            telem_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            telem_sock.bind(('127.0.0.1', 0))
            telem_sock.settimeout(2.0)
            telem_port = telem_sock.getsockname()[1]
            try:
                res_rx = subprocess.run(
                    [
                        sys.executable,
                        str(FM_DIR / 'RX' / 'fm_rx.py'),
                        '--simulate-dbm', '-80.0',
                        '--headless',
                        '--duration', '0.7',
                        '--metrics-json', str(metrics_path),
                        '--wav-out', str(wav_path),
                        '--udp-telemetry-dest', f'127.0.0.1:{telem_port}',
                        '--no-local-audio',
                    ],
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=True,
                )
                pkt, _ = telem_sock.recvfrom(65535)
                telem = json.loads(pkt.decode('utf-8'))
                self.assertIn('rf_pwr_dbm', telem)
                self.assertIn('rf_psd', telem)
            finally:
                telem_sock.close()
            self.assertIn('[fm-rx]', res_rx.stdout)
            lines = [json.loads(ln) for ln in metrics_path.read_text(encoding='utf-8').splitlines() if ln.strip()]
            self.assertGreaterEqual(len(lines), 1)
            last = lines[-1]
            self.assertAlmostEqual(last['est_rf_power_dbm'], -80.0, delta=2.0)
            self.assertGreater(last['sinad_db'], 25.0)
            self.assertTrue(wav_path.is_file() and wav_path.stat().st_size > 1000)

            res_tx = subprocess.run(
                [
                    sys.executable,
                    str(FM_DIR / 'TX' / 'fm_tx.py'),
                    '--dry-run',
                    '--source', 'tone',
                    '--headless',
                    '--duration', '0.4',
                ],
                capture_output=True,
                text=True,
                timeout=15,
                check=True,
            )
            self.assertIn('[fm-tx]', res_tx.stdout)

            # Offscreen PyQt5 GUI smoke for both RX and TX
            env = os.environ.copy()
            env['QT_QPA_PLATFORM'] = 'offscreen'
            subprocess.run(
                [
                    sys.executable,
                    str(FM_DIR / 'RX' / 'fm_rx.py'),
                    '--simulate-dbm', '-80.0',
                    '--duration', '0.25',
                    '--no-local-audio',
                ],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
                check=True,
            )
            subprocess.run(
                [
                    sys.executable,
                    str(FM_DIR / 'TX' / 'fm_tx.py'),
                    '--dry-run',
                    '--source', 'demo',
                    '--duration', '0.25',
                ],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
                check=True,
            )

    def test_voice_dsp_chain_denoiser_eq_and_agc(self):
        # 1. Flat profile stays transparent
        dsp_flat = fmc.AudioDspChain(profile='flat', nr_enabled=False, agc_enabled=False, volume=1.0)
        t = np.arange(960, dtype=np.float64) / float(fmc.AUDIO_SAMPLE_RATE)
        tone = (0.3 * np.sin(2.0 * np.pi * 1000.0 * t)).astype(np.float32)
        lr = np.column_stack([tone, tone])
        out_flat, _ = dsp_flat.process(lr, squelch_open=True)
        self.assertTrue(np.allclose(out_flat, lr, atol=1e-6))

        # 2. SpectralVoiceDenoiser suppresses stationary FM hiss > 8 dB
        rng = np.random.default_rng(99)
        dn = fmc.SpectralVoiceDenoiser()
        hiss_rms_in, hiss_rms_out = [], []
        for _ in range(12):
            noise = (0.08 * rng.standard_normal((960, 2))).astype(np.float32)
            cleaned = dn.process(noise, active=True)
            hiss_rms_in.append(float(np.sqrt(np.mean(noise ** 2))))
            hiss_rms_out.append(float(np.sqrt(np.mean(cleaned ** 2))))
        atten_db = 20.0 * math.log10(max(hiss_rms_in[-1], 1e-9) / max(hiss_rms_out[-1], 1e-9))
        self.assertGreater(atten_db, 8.0, f'NR attenuation too low: {atten_db:.2f} dB')

        # 3. Voice EQ boosts 2.6 kHz presence over 80 Hz rumble and 12 kHz hiss, and AGC lifts quiet speech
        for f_hz, store in ((80.0, 'lo'), (2600.0, 'mid'), (12000.0, 'hi')):
            dsp_v = fmc.AudioDspChain(profile='voice', nr_enabled=False, agc_enabled=False)
            sig = np.empty(0)
            for blk in range(10):
                tt = (blk * 960 + np.arange(960)) / float(fmc.AUDIO_SAMPLE_RATE)
                x = (0.2 * np.sin(2.0 * np.pi * f_hz * tt)).astype(np.float32)
                sig, _ = dsp_v.process(np.column_stack([x, x]), squelch_open=True)
            rms_v = float(np.sqrt(np.mean(sig ** 2)))
            if store == 'lo':
                rms_lo = rms_v
            elif store == 'mid':
                rms_mid = rms_v
            else:
                rms_hi = rms_v
        self.assertGreater(rms_mid, rms_lo * 2.0)
        self.assertGreater(rms_mid, rms_hi * 2.5)

        dsp_agc = fmc.AudioDspChain(profile='voice', nr_enabled=False, agc_enabled=True)
        quiet = (0.04 * np.sin(2.0 * np.pi * 1000.0 * t)).astype(np.float32)
        q_lr = np.column_stack([quiet, quiet])
        y_agc = q_lr
        for _ in range(15):
            y_agc, meta_agc = dsp_agc.process(q_lr, squelch_open=True)
        self.assertGreater(meta_agc['agc_db'], 4.0)
        self.assertLessEqual(float(np.max(np.abs(y_agc))), 1.0)

    def test_adaptive_if_bw_click_blanker_and_auto_stereo_blend(self):
        # Low-CNR noisy stereo should blend down to mono, high-CNR should stay full stereo
        mod = fmc.FmModulator(mode='wbfm', stereo=True, deemph_s=50e-6, speech_compressor=True)
        demod_low = fmc.FmDemodulator(
            mode='wbfm', stereo_enabled=True, stereo_mode='auto_blend',
            if_bw_hz=150_000.0, blanker_enabled=True, squelch_cnr_db=-100.0,
        )
        chan_weak = fmc.SimulatedFmChannel(target_dbm=-99.0, rx_gain_db=55.0, seed=11)
        t_idx = np.arange(960, dtype=np.float64)
        for blk in range(16):
            t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
            tone = (0.6 * np.sin(2.0 * np.pi * 1000.0 * t)).astype(np.float32)
            iq_tx, _ = mod.modulate_block(np.column_stack([tone, np.zeros_like(tone)]), dev_scale=1.0)
            _, meta_low = demod_low.demodulate_block(chan_weak.apply(iq_tx), rx_gain_db=55.0)
        self.assertLess(meta_low['stereo_blend_pct'], 65.0)
        self.assertLess(meta_low['if_bw_hz'], 175_000.0)

        # Verify click blanker detects and suppresses threshold clicks
        demod_blk = fmc.FmDemodulator(mode='wbfm', blanker_enabled=True, squelch_cnr_db=-100.0)
        iq = np.ones(48_000, dtype=np.complex64)
        iq[1000:1020] = np.exp(1j * np.linspace(0, 20.0, 20)).astype(np.complex64)  # extreme phase jump
        _, meta_blk = demod_blk.demodulate_block(iq)
        self.assertGreater(meta_blk['blanked_spikes'], 0)

    def test_gui_ctrl_c_sigint_exits_cleanly(self):
        env = os.environ.copy()
        env['QT_QPA_PLATFORM'] = 'offscreen'
        for script_args in (
            [str(FM_DIR / 'RX' / 'fm_rx.py'), '--simulate-dbm', '-80.0', '--no-local-audio'],
            [str(FM_DIR / 'TX' / 'fm_tx.py'), '--dry-run', '--source', 'voice'],
        ):
            proc = subprocess.Popen(
                [sys.executable, *script_args],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                deadline = time.monotonic() + 5.0
                ready = False
                while time.monotonic() < deadline:
                    line = proc.stdout.readline()
                    if 'GUI ready' in line:
                        ready = True
                        break
                    if proc.poll() is not None:
                        break
                self.assertTrue(ready, f'GUI did not reach ready state: {script_args[0]}')
                proc.send_signal(py_signal.SIGINT)
                rc = proc.wait(timeout=3.0)
                self.assertEqual(rc, 0, f'Expected clean rc=0 after Ctrl+C on {script_args[0]}, got {rc}')
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=2.0)
                proc.stdout.close()
                proc.stderr.close()

    def test_adjacent_channel_immunity_and_wave_detector_metrics(self):
        mod = fmc.FmModulator(mode='wbfm', stereo=False, deemph_s=50e-6)
        mod_adj = fmc.FmModulator(mode='wbfm', stereo=False, deemph_s=50e-6)
        chan = fmc.SimulatedFmChannel(target_dbm=-80.0, rx_gain_db=55.0, seed=7)
        demod = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, squelch_cnr_db=6.0)
        t_idx = np.arange(960, dtype=np.float64)
        t_rf = np.arange(48_000, dtype=np.float64) / float(fmc.RF_SAMPLE_RATE)
        adj_shift = np.exp(1j * 2.0 * np.pi * 200_000.0 * t_rf).astype(np.complex64)
        adj_scale = 10.0 ** ((-55.0 + 55.0 - fmc.DEFAULT_CAL_OFFSET_DB) / 20.0)

        for blk in range(10):
            t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
            tone = (0.7 * np.sin(2.0 * np.pi * 1000.0 * t)).astype(np.float32)
            adj_tone = (0.7 * np.sin(2.0 * np.pi * 1700.0 * t)).astype(np.float32)
            iq_tgt, _ = mod.modulate_block(np.column_stack([tone, tone]), dev_scale=0.35)
            iq_adj, _ = mod_adj.modulate_block(np.column_stack([adj_tone, adj_tone]), dev_scale=0.4)
            # Strong +200 kHz neighbor added cleanly without double-counting thermal noise
            rx_iq = chan.apply(iq_tgt) + (iq_adj * adj_scale * adj_shift).astype(np.complex64)
            _, meta = demod.demodulate_block(rx_iq, rx_gain_db=55.0)

        self.assertGreater(meta['cnr_db'], 25.0)
        self.assertGreater(meta['quieting_db'], 8.0)
        self.assertGreater(meta['env_coherence'], 0.85)
        self.assertTrue(meta['is_modulated'])
        self.assertTrue(meta['wave_detected'])
        self.assertEqual(meta['wave_state'], 'LOCKED')
        self.assertTrue(meta['squelch_open'])

        # Unmodulated CW spur at carrier frequency is flagged CW/SPUR; pure noise stays squelched
        demod_cw = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, squelch_cnr_db=6.0)
        cw_iq = np.exp(1j * 2.0 * np.pi * fmc.DEFAULT_LO_OFFSET_HZ * t_rf).astype(np.complex64)
        for _ in range(5):
            _, meta_cw = demod_cw.demodulate_block(chan.apply(cw_iq), rx_gain_db=55.0)
        self.assertFalse(meta_cw['is_modulated'])
        self.assertEqual(meta_cw['wave_state'], 'CW/SPUR')

        demod_noise = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, squelch_cnr_db=6.0)
        for _ in range(5):
            _, meta_noise = demod_noise.demodulate_block(chan.apply(np.zeros(48_000, dtype=np.complex64)), rx_gain_db=55.0)
        self.assertFalse(meta_noise['wave_detected'])
        self.assertEqual(meta_noise['wave_state'], 'NO SIGNAL')
        self.assertFalse(meta_noise['squelch_open'])

    def test_digital_afc_pulls_in_mistuned_carrier(self):
        mod = fmc.FmModulator(mode='wbfm', stereo=False, deemph_s=50e-6)
        mistune_hz = 12_000.0
        chan = fmc.SimulatedFmChannel(target_dbm=-75.0, rx_gain_db=55.0, cfo_hz=mistune_hz, seed=19)
        demod = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, if_bw_hz=110_000.0, afc_enabled=True)
        sinad = fmc.AudioSinadAnalyzer(band_hz=(300.0, 3400.0))
        t_idx = np.arange(960, dtype=np.float64)

        for blk in range(18):
            t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
            tone = (0.7 * np.sin(2.0 * np.pi * 1000.0 * t)).astype(np.float32)
            iq_tx, _ = mod.modulate_block(np.column_stack([tone, tone]), dev_scale=0.3)
            aud, meta = demod.demodulate_block(chan.apply(iq_tx), rx_gain_db=55.0)
            sinad.push(aud)

        self.assertTrue(meta['wave_detected'])
        self.assertLess(abs(meta['afc_hz'] - mistune_hz), 2500.0)
        m = sinad.measure(1000.0)
        self.assertGreater(m['sinad_db'], 22.0)

        demod.reset_afc()
        self.assertEqual(demod._afc_offset_hz, 0.0)

    def test_band_scanner_and_seek_find_stations_and_reject_cw_spur(self):
        sim = fmc.MultiStationSimSource(rx_gain_db=55.0)
        scanner = fmc.FmBandScanner(mode='wbfm', rx_gain_db=55.0)
        hits = scanner.scan_band(
            lambda lo: sim.capture(lo, 48_000),
            start_hz=87.5e6,
            stop_hz=108.0e6,
            step_hz=100_000.0,
            min_cnr_db=8.0,
            include_spurs=False,
        )
        freqs_mhz = [round(h['freq_hz'] / 1e6, 1) for h in hits]
        self.assertEqual(freqs_mhz, [91.0, 99.9, 104.5], f'Expected [91.0, 99.9, 104.5], got {freqs_mhz}')

        seek1 = scanner.seek_station(
            lambda lo: sim.capture(lo, 48_000),
            current_freq_hz=90.0e6,
            direction=1,
            start_hz=89.5e6,
            stop_hz=106.0e6,
            step_hz=100_000.0,
            min_cnr_db=8.0,
            include_spurs=False,
        )
        self.assertIsNotNone(seek1)
        self.assertAlmostEqual(seek1['freq_hz'], 91.0e6, delta=55_000.0)

    def test_local_audio_player_raw_pcm_stays_alive(self):
        if not any(shutil.which(cmd) for cmd in ('pw-play', 'paplay', 'aplay')):
            self.skipTest('No host PCM audio sink (pw-play/paplay/aplay) installed')
        player = fmc.LocalAudioPlayer()
        try:
            silence = np.zeros((960, 2), dtype=np.float32)
            for _ in range(10):
                player.write(silence)
            time.sleep(0.15)
            self.assertTrue(player.is_active(), f'Audio sink died unexpectedly: {player.status_label()}')
            self.assertIn('ON', player.status_label())
            player.set_muted(True)
            self.assertIn('MUTED', player.status_label())
        finally:
            player.close()

    def test_pl_dc_blocker_enables_and_restores_bypass(self):
        from unittest import mock
        if str(FM_DIR / 'RX') not in sys.path:
            sys.path.insert(0, str(FM_DIR / 'RX'))
        import fm_rx

        calls = []

        def fake_run(argv, **kwargs):
            env = kwargs['env']
            self.assertEqual(Path(argv[-2]).name, 'board-ssh.sh')
            calls.append((f"{env['BOARD_USER']}@{env['BOARD_IP']}", argv[-1]))
            return subprocess.CompletedProcess(argv, 0, stdout='', stderr='')

        with mock.patch.object(fmc.subprocess, 'run', side_effect=fake_run):
            ok = fmc.configure_pl_slot('ip:192.168.5.201', mode='dc_blocker', dc_shift=6)
            self.assertTrue(ok)
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][0], 'root@192.168.5.201')
            self.assertIn('0x44464531', calls[0][1])
            self.assertIn('0x00000066', calls[0][1])

        calls.clear()
        with mock.patch.object(fmc.subprocess, 'run', side_effect=fake_run), \
             mock.patch.object(fmc, 'PlutoFmRxDevice') as mock_dev:
            mock_dev.return_value.close = mock.MagicMock()
            args = fm_rx.build_parser().parse_args([
                '--rx-uri', 'ip:192.168.5.201',
                '--freq', '95.6e6',
                '--rx-gain', '55',
                '--pl-dc-blocker',
                '--no-local-audio',
                '--headless',
            ])
            fm_rx._resolve_dsp_defaults(args)
            eng = fm_rx.FmRxEngine(args)
            self.assertIn('0x00000066', calls[0][1])
            eng.close()
            self.assertEqual(len(calls), 2)
            self.assertIn('0x00000083', calls[1][1])

    def test_bypass_vs_dfe_dc_separation_and_auto_if_bw(self):
        # 1. Separate DC path: bypass (pl_dc_active=False) tracks & subtracts complex LO DC on host,
        # while pl_dfe (pl_dc_active=True) trusts FPGA dfe_dc_blocker and skips redundant host subtraction.
        mod = fmc.FmModulator(mode='wbfm', stereo=False, deemph_s=50e-6)
        chan = fmc.SimulatedFmChannel(target_dbm=-80.0, rx_gain_db=50.0, dc_offset_dbfs=-25.0, seed=31)
        d_bypass = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, pl_dc_active=False, squelch_cnr_db=-100.0)
        d_dfe = fmc.FmDemodulator(mode='wbfm', stereo_enabled=False, pl_dc_active=True, squelch_cnr_db=-100.0)
        sinad = fmc.AudioSinadAnalyzer()
        t_idx = np.arange(960, dtype=np.float64)
        for blk in range(18):
            t = (blk * 960 + t_idx) / float(fmc.AUDIO_SAMPLE_RATE)
            tone = np.sin(2.0 * np.pi * 1000.0 * t).astype(np.float32)
            iq_tx, _ = mod.modulate_block(np.column_stack([tone, tone]), dev_scale=0.30)
            iq_rx = chan.apply(iq_tx)
            aud_b, meta_b = d_bypass.demodulate_block(iq_rx, rx_gain_db=50.0)
            _, meta_d = d_dfe.demodulate_block(iq_rx, rx_gain_db=50.0)
            if blk >= 5:
                sinad.push(aud_b)
        self.assertEqual(meta_b['dc_mode'], 'host_sw')
        self.assertEqual(meta_d['dc_mode'], 'pl_dfe')
        self.assertIsNotNone(d_bypass._dc_ema_rf)
        self.assertGreater(abs(d_bypass._dc_ema_rf), 0.02)
        self.assertIsNone(d_dfe._dc_ema_rf)
        self.assertGreater(sinad.measure(1000.0)['sinad_db'], 40.0)

        # 2. Adaptive WBFM auto-IF BW narrows cleanly below 12 dB C/N and widens back above 19 dB C/N
        chan_weak = fmc.SimulatedFmChannel(target_dbm=-108.0, rx_gain_db=50.0, seed=41)
        chan_strong = fmc.SimulatedFmChannel(target_dbm=-80.0, rx_gain_db=50.0, seed=42)
        d_auto = fmc.FmDemodulator(mode='wbfm', if_bw_hz=0.0, stereo_enabled=True, squelch_cnr_db=-100.0)
        enbw_start = d_auto._wbfm_enbw_hz
        zero_tone = np.zeros((960, 2), dtype=np.float32)
        for _ in range(18):
            iq_tx, _ = mod.modulate_block(zero_tone)
            d_auto.demodulate_block(chan_weak.apply(iq_tx), rx_gain_db=50.0)
        enbw_weak = d_auto._wbfm_enbw_hz
        self.assertLess(enbw_weak, enbw_start * 0.75)

        for _ in range(25):
            iq_tx, _ = mod.modulate_block(zero_tone)
            d_auto.demodulate_block(chan_strong.apply(iq_tx), rx_gain_db=50.0)
        enbw_strong = d_auto._wbfm_enbw_hz
        self.assertAlmostEqual(enbw_strong, enbw_start, delta=100.0)

    def test_gui_log_console_and_board_dmesg_helper(self):
        from unittest import mock
        if str(FM_DIR / 'RX') not in sys.path:
            sys.path.insert(0, str(FM_DIR / 'RX'))
        import fm_rx

        with mock.patch.object(
            fmc.subprocess,
            'run',
            return_value=subprocess.CompletedProcess(['ssh'], 0, stdout='[    0.00] Booting Linux\n[PL] MAGIC=0x44464531 CTRL=0x00000066\n', stderr=''),
        ):
            lines = fmc.fetch_board_dmesg('ip:192.168.5.201', lines=40)
            self.assertEqual(len(lines), 2)
            self.assertIn('0x44464531', lines[1])

        args = fm_rx.build_parser().parse_args([
            '--simulate-dbm', '-80.0',
            '--log-level', 'TRACE',
            '--headless',
            '--no-local-audio',
        ])
        fm_rx._resolve_dsp_defaults(args)
        eng = fm_rx.FmRxEngine(args)
        try:
            init_logs = eng.drain_logs()
            self.assertTrue(any('[INFO] [INIT]' in ln for ln in init_logs))
            for _ in range(10):
                eng.step_once()
            trace_logs = eng.drain_logs()
            self.assertTrue(any('[TRACE] [PIPE]' in ln for ln in trace_logs))
            eng.set_log_level('WARN')
            eng.log_event('TEST', 'suppressed trace', level='TRACE')
            eng.log_event('TEST', 'visible warn', level='WARN')
            recs = eng.drain_log_records()
            self.assertFalse(any('suppressed trace' in ln for (_, ln) in recs))
            self.assertTrue(any('visible warn' in ln for (_, ln) in recs))
        finally:
            eng.close()


if __name__ == '__main__':
    unittest.main()
