#!/usr/bin/env python3
"""Split FM Radio Receiver for PlutoSky 7020 (stock v0.38 over Ethernet libiio).

Supports WBFM (mono & 19/38 kHz stereo MPX) and NBFM, live Ethernet UDP PCM
streaming, local host playback, WAV recording, and calibrated -80 dBm RF power
+ 1 kHz audio SINAD measurements (PyQt5 inspector GUI or --headless CLI).
"""
from __future__ import annotations

import argparse
import json
import math
import os
import signal
import socket
import subprocess
import sys
import threading
import time
import wave
from collections import deque
from pathlib import Path

import numpy as np

_PARENT = str(Path(__file__).resolve().parent.parent)
if _PARENT not in sys.path:
    sys.path.insert(0, _PARENT)

import fm_radio_common as fmc  # noqa: E402


_LOG_LEVELS = {
    'TRACE': 5,
    'DEBUG': 10,
    'INFO': 20,
    'WARN': 30,
    'ERROR': 40,
}

_IF_BW_MAP = {
    'auto': 0.0,
    '220k': 220_000.0,
    '150k': 150_000.0,
    '110k': 110_000.0,
    '16k': 16_000.0,
    '12.5k': 12_500.0,
}

KNOWN_FM_STATIONS_MHZ = {
    87.7: 'VOH FM 87.7',
    91.0: 'VOV Traffic 91.0',
    95.6: 'VOH FM 95.6',
    99.9: 'VOH FM 99.9',
}


def _station_tag(freq_hz: float) -> str:
    mhz = float(freq_hz) / 1e6
    for ref_mhz, name in KNOWN_FM_STATIONS_MHZ.items():
        if abs(mhz - ref_mhz) <= 0.055:
            return name
    return ''


def _parse_if_bw(val: str) -> float:
    s = str(val).strip().lower()
    if s in _IF_BW_MAP:
        return _IF_BW_MAP[s]
    if s.endswith('k'):
        return float(s[:-1]) * 1000.0
    return float(s)


class FmRxEngine:
    """Thread-safe FM receiver processing loop (live PlutoSky or -80 dBm simulator)."""

    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.mode = args.mode
        self.freq_hz = float(args.freq)
        self.rx_gain_db = float(args.rx_gain)
        self.gain_mode = args.gain_mode
        self.lo_offset_hz = float(args.lo_offset)
        self.deemph_s = float(args.deemph)
        self.stereo = bool(args.stereo)
        self.stereo_mode = args.stereo_mode if self.stereo else 'mono'
        self.if_bw_label = str(args.if_bw)
        self.if_bw_hz = _parse_if_bw(self.if_bw_label)
        self.squelch_db = float(args.squelch_db)
        self.cal_offset_db = float(args.cal_offset_db)
        self.test_tone_hz = float(args.test_tone_hz)

        self.demod = fmc.FmDemodulator(
            mode=self.mode,
            rf_fs=fmc.RF_SAMPLE_RATE,
            audio_fs=fmc.AUDIO_SAMPLE_RATE,
            deemph_s=self.deemph_s,
            stereo_enabled=self.stereo,
            stereo_mode=self.stereo_mode,
            if_bw_hz=self.if_bw_hz,
            pilot_notch=bool(args.pilot_notch),
            blanker_enabled=bool(args.blanker),
            afc_enabled=bool(getattr(args, 'afc', True)),
            lo_offset_hz=self.lo_offset_hz,
            squelch_cnr_db=self.squelch_db,
        )
        self.audio_dsp = fmc.AudioDspChain(
            audio_fs=fmc.AUDIO_SAMPLE_RATE,
            profile=args.audio_profile,
            nr_enabled=bool(args.nr),
            agc_enabled=bool(args.audio_agc),
            volume=float(args.volume),
        )
        self.sinad = fmc.AudioSinadAnalyzer(
            audio_fs=fmc.AUDIO_SAMPLE_RATE,
            band_hz=fmc.FM_MODES[self.mode]['sinad_band_hz'],
        )

        self.dev: fmc.PlutoFmRxDevice | None = None
        self._sim_mod: fmc.FmModulator | None = None
        self._sim_src: fmc.AudioSourceGenerator | None = None
        self._sim_chan: fmc.SimulatedFmChannel | None = None
        self._sim_band: fmc.MultiStationSimSource | None = None
        self._io_lock = threading.RLock()
        self._dsp_lock = threading.Lock()
        self._scanner = fmc.FmBandScanner(
            mode=self.mode,
            rx_gain_db=self.rx_gain_db,
            cal_offset_db=self.cal_offset_db,
            lo_offset_hz=self.lo_offset_hz,
        )

        self._pl_dc_restore_uri: str | None = None
        if getattr(args, 'simulate_band', False):
            self._sim_band = fmc.MultiStationSimSource(
                rx_gain_db=self.rx_gain_db,
                cal_offset_db=self.cal_offset_db,
            )
        elif args.simulate_dbm is not None:
            self._sim_mod = fmc.FmModulator(
                mode=self.mode,
                deemph_s=self.deemph_s,
                stereo=bool(args.sim_stereo and self.mode == 'wbfm'),
                lo_offset_hz=self.lo_offset_hz,
            )
            self._sim_src = fmc.AudioSourceGenerator(
                source=args.sim_source,
                tone_hz=self.test_tone_hz,
            )
            self._sim_chan = fmc.SimulatedFmChannel(
                target_dbm=float(args.simulate_dbm),
                rx_gain_db=self.rx_gain_db,
                cal_offset_db=self.cal_offset_db,
            )
        else:
            rx_uri = args.rx_uri or f'ip:{args.rx_ip}'
            if getattr(args, 'pl_dc_blocker', False):
                shift = max(4, min(14, int(getattr(args, 'pl_dc_shift', 6))))
                if fmc.configure_pl_slot(rx_uri, mode='dc_blocker', dc_shift=shift):
                    self._pl_dc_restore_uri = rx_uri
                    self.demod.set_params(pl_dc_active=True)
                    ctrl_hex = (shift << 4) | 0x06
                    print(f'[fm-rx] PL dfe_rf RX DC blocker enabled (CTRL=0x{ctrl_hex:08X}, shift={shift})', flush=True)
            elif args.ensure_pl_bypass:
                fmc.ensure_pl_bypass(rx_uri)
            self.dev = fmc.PlutoFmRxDevice(
                uri=rx_uri,
                freq_hz=self.freq_hz,
                lo_offset_hz=self.lo_offset_hz,
                rx_gain_db=self.rx_gain_db,
                gain_mode=self.gain_mode,
                buf_samples=48_000,
            )

        self.udp_tx: fmc.UdpAudioSender | None = None
        if args.udp_audio_dest:
            host, port = fmc.parse_host_port(args.udp_audio_dest, '127.0.0.1', fmc.DEFAULT_AUDIO_PORT)
            self.udp_tx = fmc.UdpAudioSender(host, port, fmt=args.udp_format)

        self._telem_sock: socket.socket | None = None
        self._telem_dest: tuple[str, int] | None = None
        if getattr(args, 'udp_telemetry_dest', ''):
            thost, tport = fmc.parse_host_port(args.udp_telemetry_dest, '127.0.0.1', 9952)
            self._telem_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            self._telem_dest = (thost, int(tport))

        self.local_audio: fmc.LocalAudioPlayer | None = None
        if args.local_audio:
            self.local_audio = fmc.LocalAudioPlayer()

        self.wav_file: wave.Wave_write | None = None
        if args.wav_out:
            Path(args.wav_out).parent.mkdir(parents=True, exist_ok=True)
            self.wav_file = wave.open(args.wav_out, 'wb')
            self.wav_file.setnchannels(2)
            self.wav_file.setsampwidth(2)
            self.wav_file.setframerate(fmc.AUDIO_SAMPLE_RATE)

        self.metrics_fh = None
        if args.metrics_json:
            Path(args.metrics_json).parent.mkdir(parents=True, exist_ok=True)
            self.metrics_fh = open(args.metrics_json, 'w', encoding='utf-8')

        self._stop = threading.Event()
        self._pause_reader = threading.Event()
        self._lock = threading.Lock()
        self._log_lock = threading.Lock()
        req_lvl = str(getattr(args, 'log_level', 'INFO')).upper()
        self._log_level_name = req_lvl if req_lvl in _LOG_LEVELS else 'INFO'
        self._log_level_num = _LOG_LEVELS[self._log_level_name]
        self._log_buf: deque[tuple[int, str]] = deque(maxlen=600)
        self._log_state: dict = {}
        self._log_hb_ts = time.monotonic()
        self._log_hb_blocks = 0
        self._rx_q: deque[np.ndarray] = deque(maxlen=16)
        self._rx_cond = threading.Condition()
        self._rx_drops = 0
        self._hw_poll_ts = 0.0
        self._hw_telem = {'rssi_db': None, 'hw_gain_db': self.rx_gain_db}
        self._last_sinad_m: dict = {
            'sinad_db': 0.0,
            'snr_db': 0.0,
            'thd_pct': 0.0,
            'tone_hz': 0.0,
            'audio_rms_dbfs': -120.0,
            'freqs_hz': np.array([], dtype=np.float32),
            'spec_db': np.array([], dtype=np.float32),
        }
        self._last_rf_f = np.array([], dtype=np.float32)
        self._last_rf_p = np.array([], dtype=np.float32)
        self._last_mpx_f = np.array([], dtype=np.float32)
        self._last_mpx_p = np.array([], dtype=np.float32)
        self._latest: dict = {
            'blocks': 0,
            'rx_drops': 0,
            'est_rf_power_dbm': -120.0,
            'noise_floor_dbm': -120.0,
            'cnr_db': 0.0,
            'sinad_db': 0.0,
            'snr_db': 0.0,
            'thd_pct': 0.0,
            'tone_hz': 0.0,
            'cfo_hz': 0.0,
            'afc_hz': 0.0,
            'quieting_db': 0.0,
            'env_coherence': 0.0,
            'is_modulated': False,
            'wave_score': 0.0,
            'wave_detected': False,
            'wave_state': 'NO SIGNAL',
            'peak_dev_khz': 0.0,
            'rms_dev_khz': 0.0,
            'pilot_db': -90.0,
            'stereo_locked': False,
            'stereo_blend_pct': 0.0,
            'blanked_spikes': 0,
            'if_bw_hz': 200_000.0,
            'nr_db': 0.0,
            'agc_db': 0.0,
            'squelch_open': False,
            'rssi_db': None,
            'hw_gain_db': self.rx_gain_db,
            'udp_packets': 0,
            'audio_sink': self.local_audio.status_label() if self.local_audio else 'off',
            'audio_rms_dbfs': -120.0,
            'rf_freqs_khz': np.array([], dtype=np.float32),
            'rf_psd_db': np.array([], dtype=np.float32),
            'mpx_freqs_khz': np.array([], dtype=np.float32),
            'mpx_psd_db': np.array([], dtype=np.float32),
            'aud_freqs_khz': np.array([], dtype=np.float32),
            'aud_psd_db': np.array([], dtype=np.float32),
            'audio_scope': np.zeros((240, 2), dtype=np.float32),
            'iq_ch': np.zeros(0, dtype=np.complex64),
        }
        self._thread: threading.Thread | None = None
        self._reader_thread: threading.Thread | None = None
        self._error: str | None = None
        self.log_event(
            'INIT',
            f'uri={args.rx_uri or f"ip:{args.rx_ip}" if self.dev else "SIM"} mode={self.mode} '
            f'freq={self.freq_hz/1e6:.3f}MHz gain={self.rx_gain_db:.1f}dB({self.gain_mode}) '
            f'sq={self.squelch_db:.1f}dB dc={"pl_dfe" if self.demod.pl_dc_active else "host_sw"} '
            f'spk={self.local_audio.status_label() if self.local_audio else "off"} lvl={self._log_level_name}',
            level='INFO',
        )

    def set_log_level(self, level: str):
        lvl_name = str(level).upper()
        if lvl_name not in _LOG_LEVELS:
            return
        self._log_level_name = lvl_name
        self._log_level_num = _LOG_LEVELS[lvl_name]
        self.log_event('CTRL', f'Console log level -> {lvl_name}', level='INFO')

    def log_event(self, tag: str, msg: str, level: str = 'INFO'):
        lvl_name = str(level).upper()
        lvl_num = _LOG_LEVELS.get(lvl_name, 20)
        if lvl_num < self._log_level_num and lvl_num < _LOG_LEVELS['INFO']:
            return
        ts_str = time.strftime('%H:%M:%S')
        ms = int((time.time() % 1.0) * 1000.0)
        line = f'{ts_str}.{ms:03d} [{lvl_name}] [{tag}] {msg}'
        with self._log_lock:
            self._log_buf.append((lvl_num, line))

    def drain_log_records(self) -> list[tuple[int, str]]:
        with self._log_lock:
            if not self._log_buf:
                return []
            recs = list(self._log_buf)
            self._log_buf.clear()
            return recs

    def drain_logs(self) -> list[str]:
        return [ln for (_, ln) in self.drain_log_records()]

    def update_params(
        self,
        freq_hz: float | None = None,
        mode: str | None = None,
        rx_gain_db: float | None = None,
        gain_mode: str | None = None,
        squelch_db: float | None = None,
        cal_offset_db: float | None = None,
        stereo: bool | None = None,
        stereo_mode: str | None = None,
        if_bw: str | float | None = None,
        pilot_notch: bool | None = None,
        blanker: bool | None = None,
        afc_enabled: bool | None = None,
        audio_profile: str | None = None,
        nr_enabled: bool | None = None,
        agc_enabled: bool | None = None,
        volume: float | None = None,
        muted: bool | None = None,
    ):
        with self._io_lock:
            if freq_hz is not None and float(freq_hz) != self.freq_hz:
                self.freq_hz = float(freq_hz)
                if self.dev is not None:
                    self.dev.set_frequency(self.freq_hz)
            if rx_gain_db is not None or gain_mode is not None:
                new_g = self.rx_gain_db if rx_gain_db is None else float(rx_gain_db)
                new_m = self.gain_mode if gain_mode is None else str(gain_mode)
                self.rx_gain_db = new_g
                self.gain_mode = new_m
                if self.dev is not None:
                    self.dev.set_rx_gain(new_g, new_m)
                if self._sim_chan is not None:
                    self._sim_chan.rx_gain_db = new_g
                if self._sim_band is not None:
                    self._sim_band.rx_gain_db = new_g
                self._scanner.rx_gain_db = new_g
            if cal_offset_db is not None:
                self.cal_offset_db = float(cal_offset_db)
                if self._sim_chan is not None:
                    self._sim_chan.cal_offset_db = self.cal_offset_db
                if self._sim_band is not None:
                    self._sim_band.cal_offset_db = self.cal_offset_db
                self._scanner.cal_offset_db = self.cal_offset_db
            if mode is not None:
                self._scanner.mode = mode

        with self._dsp_lock:
            if freq_hz is not None:
                self.demod.reset_afc()
            if mode is not None:
                self.mode = mode
                self.sinad.set_band(fmc.FM_MODES[mode]['sinad_band_hz'])
            if stereo_mode is not None:
                self.stereo_mode = str(stereo_mode)
                self.stereo = (self.stereo_mode != 'mono')
            elif stereo is not None:
                self.stereo = bool(stereo)
                self.stereo_mode = 'auto_blend' if self.stereo else 'mono'
            if squelch_db is not None:
                self.squelch_db = float(squelch_db)
            if if_bw is not None:
                self.if_bw_label = str(if_bw)
                self.if_bw_hz = _parse_if_bw(if_bw)

            self.demod.set_params(
                mode=self.mode,
                stereo_enabled=self.stereo,
                stereo_mode=self.stereo_mode,
                if_bw_hz=self.if_bw_hz,
                pilot_notch=pilot_notch,
                blanker_enabled=blanker,
                afc_enabled=afc_enabled,
                squelch_cnr_db=self.squelch_db,
            )
            if self._sim_mod is not None:
                self._sim_mod.set_params(mode=self.mode, stereo=bool(self.stereo and self.args.sim_stereo))

            self.audio_dsp.set_params(
                profile=audio_profile,
                nr_enabled=nr_enabled,
                agc_enabled=agc_enabled,
                volume=volume,
            )
            if muted is not None:
                if (not muted) and self.local_audio is None:
                    self.local_audio = fmc.LocalAudioPlayer()
                if self.local_audio is not None:
                    self.local_audio.set_muted(muted)

    def _read_at_lo(self, lo_hz: float) -> np.ndarray:
        if self._sim_band is not None:
            return self._sim_band.capture(lo_hz, 48_000)
        if self.dev is not None:
            return self.dev.read_at_lo(lo_hz)
        if self._sim_chan is not None and self._sim_mod is not None and self._sim_src is not None:
            target_rf = lo_hz + self.lo_offset_hz
            if abs(target_rf - self.freq_hz) < 120_000.0:
                tx_iq, _ = self._sim_mod.modulate_block(self._sim_src.next_block(960))
                rx_iq = self._sim_chan.apply(tx_iq)
                df = self.freq_hz - target_rf
                if abs(df) > 1.0:
                    t = np.arange(len(rx_iq), dtype=np.float64) / float(fmc.RF_SAMPLE_RATE)
                    rx_iq = (rx_iq * np.exp(1j * 2.0 * np.pi * df * t)).astype(np.complex64)
                return rx_iq
            return self._sim_chan.apply(np.zeros(48_000, dtype=np.complex64))
        return np.zeros(48_000, dtype=np.complex64)

    def scan_band(
        self,
        start_hz: float = 87.5e6,
        stop_hz: float = 108.0e6,
        step_hz: float = 100_000.0,
        min_cnr_db: float = 8.0,
        include_spurs: bool = False,
    ) -> list[dict]:
        self._pause_reader.set()
        try:
            with self._io_lock:
                stations = self._scanner.scan_band(
                    self._read_at_lo,
                    start_hz=start_hz,
                    stop_hz=stop_hz,
                    step_hz=step_hz,
                    min_cnr_db=min_cnr_db,
                    include_spurs=include_spurs,
                )
                if self.dev is not None:
                    self.dev.set_frequency(self.freq_hz)
                with self._rx_cond:
                    self._rx_q.clear()
                return stations
        finally:
            self._pause_reader.clear()

    def seek_station(
        self,
        direction: int = 1,
        start_hz: float = 87.5e6,
        stop_hz: float = 108.0e6,
        step_hz: float = 100_000.0,
        min_cnr_db: float = 8.0,
        include_spurs: bool = False,
    ) -> dict | None:
        self._pause_reader.set()
        try:
            with self._io_lock:
                hit = self._scanner.seek_station(
                    self._read_at_lo,
                    current_freq_hz=self.freq_hz,
                    direction=direction,
                    start_hz=start_hz,
                    stop_hz=stop_hz,
                    step_hz=step_hz,
                    min_cnr_db=min_cnr_db,
                    include_spurs=include_spurs,
                )
                if hit is not None:
                    self.update_params(freq_hz=float(hit['freq_hz']))
                elif self.dev is not None:
                    self.dev.set_frequency(self.freq_hz)
                with self._rx_cond:
                    self._rx_q.clear()
                return hit
        finally:
            self._pause_reader.clear()

    def _compute_psd(self, x: np.ndarray, fs: float, two_sided: bool) -> tuple[np.ndarray, np.ndarray]:
        n = min(4096, 1 << int(math.floor(math.log2(max(256, len(x))))))
        if n < 256:
            return np.array([], dtype=np.float32), np.array([], dtype=np.float32)
        seg = x[:n]
        win = np.hanning(n)
        norm = float(np.sum(win ** 2) * n)
        if two_sided:
            spec = np.fft.fftshift(np.fft.fft(seg * win, n=n))
            freqs = np.fft.fftshift(np.fft.fftfreq(n, d=1.0 / fs)) / 1000.0
        else:
            spec = np.fft.rfft(seg * win, n=n)
            freqs = np.fft.rfftfreq(n, d=1.0 / fs) / 1000.0
        psd_db = 10.0 * np.log10(np.maximum((np.abs(spec) ** 2) / norm, 1e-12))
        return freqs.astype(np.float32), psd_db.astype(np.float32)

    def _reader_loop(self):
        reads = 0
        try:
            while not self._stop.is_set():
                if self._pause_reader.is_set():
                    time.sleep(0.005)
                    continue
                with self._io_lock:
                    if self._stop.is_set() or self._pause_reader.is_set():
                        continue
                    rx_iq = self.dev.read_block()
                    reads += 1
                    if len(rx_iq) > 0 and (reads == 1 or (reads % 100) == 0):
                        hw = self.dev.poll_hw_telemetry()
                        self._hw_telem = hw
                        self.rx_gain_db = float(hw['hw_gain_db'])
                if len(rx_iq) == 0:
                    continue
                with self._rx_cond:
                    if len(self._rx_q) == self._rx_q.maxlen:
                        self._rx_drops += 1
                    self._rx_q.append(rx_iq)
                    self._rx_cond.notify()
        except Exception as exc:
            self._error = str(exc)
            with self._rx_cond:
                self._rx_cond.notify_all()

    def step_once(self):
        t0 = time.monotonic()
        if self.dev is not None and self._reader_thread is not None:
            with self._rx_cond:
                while not self._rx_q and not self._stop.is_set() and not self._error:
                    self._rx_cond.wait(timeout=0.1)
                if self._stop.is_set() or (self._error and not self._rx_q):
                    return
                rx_iq = self._rx_q.popleft()
        else:
            with self._io_lock:
                if self._sim_band is not None:
                    rx_iq = self._sim_band.capture(self.freq_hz - self.lo_offset_hz, 48_000)
                    time.sleep(0.005)
                elif self._sim_chan is not None and self._sim_mod is not None and self._sim_src is not None:
                    aud_in = self._sim_src.next_block(960)
                    dev_scale = 1.0
                    if self.args.sim_source == 'tone' and self.mode == 'wbfm' and not self.args.sim_stereo:
                        dev_scale = fmc.FM_MODES['wbfm']['default_tone_dev_hz'] / fmc.FM_MODES['wbfm']['max_dev_hz']
                    elif self.args.sim_source == 'tone' and self.mode == 'nbfm':
                        dev_scale = fmc.FM_MODES['nbfm']['default_tone_dev_hz'] / fmc.FM_MODES['nbfm']['max_dev_hz']
                    tx_iq, _ = self._sim_mod.modulate_block(aud_in, dev_scale=dev_scale)
                    rx_iq = self._sim_chan.apply(tx_iq)
                    # Simulate real-time 20 ms block pacing lightly without slowing tests unnecessarily
                    time.sleep(0.005)
                else:
                    rx_iq = self.dev.read_block()
                    if len(rx_iq) == 0:
                        return
                    if (t0 - self._hw_poll_ts) >= 2.0:
                        self._hw_poll_ts = t0
                        self._hw_telem = self.dev.poll_hw_telemetry()
                        self.rx_gain_db = float(self._hw_telem['hw_gain_db'])

        blk_num = int(self._latest['blocks']) + 1
        with self._dsp_lock:
            raw_audio_lr, meta = self.demod.demodulate_block(
                rx_iq,
                rx_gain_db=self.rx_gain_db,
                cal_offset_db=self.cal_offset_db,
            )
            self.sinad.push(raw_audio_lr)
            audio_lr, dsp_m = self.audio_dsp.process(raw_audio_lr, squelch_open=bool(meta.get('squelch_open', True)))

        if self.udp_tx is not None and len(audio_lr) > 0:
            self.udp_tx.send_audio(audio_lr)
        if self.local_audio is not None and len(audio_lr) > 0:
            self.local_audio.write(audio_lr)
        if self.wav_file is not None and len(audio_lr) > 0:
            pcm = np.clip(np.rint(audio_lr * 32767.0), -32768.0, 32767.0).astype('<i2')
            self.wav_file.writeframes(pcm.tobytes())

        want_telem = self._telem_sock is not None and self._telem_dest is not None and (blk_num % 5 == 0)
        want_gui_fft = (not self.args.headless) and (blk_num == 1 or (blk_num % 4 == 0))
        want_sinad = want_gui_fft or want_telem or (blk_num == 1) or (blk_num % 10 == 0)
        if want_sinad:
            with self._dsp_lock:
                self._last_sinad_m = self.sinad.measure(self.test_tone_hz)
        sinad_m = self._last_sinad_m

        if want_gui_fft or want_telem:
            rf_f, rf_p = self._compute_psd(meta['z_if480'], float(fmc.IF_SAMPLE_RATE), two_sided=True)
            mpx_fs = float(fmc.IF_SAMPLE_RATE if self.mode == 'wbfm' else fmc.AUDIO_SAMPLE_RATE)
            mpx_f, mpx_p = self._compute_psd(meta['mpx'], mpx_fs, two_sided=False)
            mpx_mask = mpx_f <= (65.0 if self.mode == 'wbfm' else 8.0)
            self._last_rf_f, self._last_rf_p = rf_f, rf_p
            self._last_mpx_f, self._last_mpx_p = mpx_f[mpx_mask], mpx_p[mpx_mask]

        snap = {
            'blocks': blk_num,
            'rx_drops': int(self._rx_drops),
            'est_rf_power_dbm': float(meta['est_rf_power_dbm']),
            'noise_floor_dbm': float(meta['noise_floor_dbm']),
            'cnr_db': float(meta['cnr_db']),
            'sinad_db': float(sinad_m['sinad_db']),
            'snr_db': float(sinad_m['snr_db']),
            'thd_pct': float(sinad_m['thd_pct']),
            'tone_hz': float(sinad_m['tone_hz']),
            'cfo_hz': float(meta['cfo_hz']),
            'afc_hz': float(meta.get('afc_hz', 0.0)),
            'quieting_db': float(meta.get('quieting_db', 0.0)),
            'env_coherence': float(meta.get('env_coherence', 0.0)),
            'is_modulated': bool(meta.get('is_modulated', False)),
            'wave_score': float(meta.get('wave_score', 0.0)),
            'wave_detected': bool(meta.get('wave_detected', False)),
            'wave_state': str(meta.get('wave_state', 'NO SIGNAL')),
            'peak_dev_khz': float(meta['peak_dev_khz']),
            'rms_dev_khz': float(meta['rms_dev_khz']),
            'pilot_db': float(meta['pilot_db']),
            'stereo_locked': bool(meta['stereo_locked']),
            'stereo_blend_pct': float(meta.get('stereo_blend_pct', 0.0)),
            'blanked_spikes': int(meta.get('blanked_spikes', 0)),
            'if_bw_hz': float(meta.get('if_bw_hz', 200_000.0)),
            'nr_db': float(dsp_m.get('nr_db', 0.0)),
            'agc_db': float(dsp_m.get('agc_db', 0.0)),
            'squelch_open': bool(meta['squelch_open']),
            'rssi_db': self._hw_telem['rssi_db'],
            'hw_gain_db': float(self.rx_gain_db),
            'udp_packets': self.udp_tx.packets_sent if self.udp_tx else 0,
            'audio_sink': self.local_audio.status_label() if self.local_audio else 'off',
            'audio_rms_dbfs': float(sinad_m['audio_rms_dbfs']),
            'rf_freqs_khz': self._last_rf_f,
            'rf_psd_db': self._last_rf_p,
            'mpx_freqs_khz': self._last_mpx_f,
            'mpx_psd_db': self._last_mpx_p,
            'aud_freqs_khz': (sinad_m['freqs_hz'] / 1000.0).astype(np.float32) if len(sinad_m['freqs_hz']) else np.array([], dtype=np.float32),
            'aud_psd_db': sinad_m['spec_db'],
            'audio_scope': audio_lr[:360].copy(),
            'iq_ch': meta['z_ch'][:600].copy(),
        }
        with self._lock:
            self._latest = snap

        # Emit tiered logs (ERROR / WARN / INFO / DEBUG / TRACE) for GUI Log Console
        prev = self._log_state
        if prev.get('sq') != snap['squelch_open']:
            self.log_event(
                'S4',
                f"Squelch -> {'OPEN' if snap['squelch_open'] else 'MUTE'} "
                f"(C/N={snap['cnr_db']:.1f} dB, Q={snap['quieting_db']:.1f} dB, thr={self.squelch_db:.1f} dB)",
                level='INFO' if snap['squelch_open'] else 'WARN',
            )
            prev['sq'] = snap['squelch_open']
        if prev.get('wave') != snap['wave_state']:
            self.log_event(
                'S2',
                f"Wave lock -> {snap['wave_state']} (C/N={snap['cnr_db']:.1f} dB, Q={snap['quieting_db']:.1f} dB)",
                level='WARN' if snap['wave_state'] in ('NO SIGNAL', 'CW/SPUR') else 'INFO',
            )
            prev['wave'] = snap['wave_state']
        if prev.get('stereo') != snap['stereo_locked'] and self.mode == 'wbfm':
            self.log_event('S3', f"19k Pilot -> {'LOCKED' if snap['stereo_locked'] else 'MONO'} ({snap['pilot_db']:.1f} dBc)", level='INFO')
            prev['stereo'] = snap['stereo_locked']
        if abs(prev.get('if_bw', snap['if_bw_hz']) - snap['if_bw_hz']) > 2_000.0 or 'if_bw' not in prev:
            self.log_event('S2', f"IF ENBW -> {snap['if_bw_hz']/1000.0:.1f} kHz (C/N={snap['cnr_db']:.1f} dB)", level='INFO')
            prev['if_bw'] = snap['if_bw_hz']
        if snap['rx_drops'] > prev.get('drops', 0):
            delta = snap['rx_drops'] - prev.get('drops', 0)
            self.log_event('S1', f"RX DMA drops +{delta} (total={snap['rx_drops']})", level='WARN')
        prev['drops'] = snap['rx_drops']
        if prev.get('sink') != snap['audio_sink']:
            sink_lvl = 'ERROR' if snap['audio_sink'] == 'unavailable' else 'INFO'
            self.log_event('S4', f"Audio sink -> {snap['audio_sink']}", level=sink_lvl)
            prev['sink'] = snap['audio_sink']
        if snap['blanked_spikes'] >= 80 and (blk_num % 25 == 0):
            self.log_event('S3', f"High impulse burst: {snap['blanked_spikes']} spikes blanked", level='WARN')

        if self._log_level_num <= _LOG_LEVELS['TRACE'] and (blk_num % 10 == 0):
            aud_q_len = len(self.local_audio._queue) if self.local_audio else 0
            self.log_event(
                'PIPE',
                f"blk={blk_num} pwr={snap['est_rf_power_dbm']:+.1f} noise={snap['noise_floor_dbm']:+.1f} "
                f"cnr={snap['cnr_db']:.1f} Q={snap['quieting_db']:.1f} coh={snap['env_coherence']:.2f} "
                f"spk={snap['blanked_spikes']} agc={snap['agc_db']:+.1f} nr=-{snap['nr_db']:.1f} "
                f"rxq={len(self._rx_q)} audq={aud_q_len}",
                level='TRACE',
            )

        if self._log_level_num <= _LOG_LEVELS['DEBUG'] and (blk_num % 50 == 0):
            aud_q_len = len(self.local_audio._queue) if self.local_audio else 0
            self.log_event(
                'DSP',
                f"cfo={snap['cfo_hz']:+.0f}Hz(afc={snap['afc_hz']:+.0f}) rssi={snap['rssi_db']} "
                f"dev={snap['peak_dev_khz']:.1f}/{snap['rms_dev_khz']:.1f}kHz "
                f"blend={snap['stereo_blend_pct']:.0f}% sinad={snap['sinad_db']:.1f}dB thd={snap['thd_pct']:.2f}% "
                f"aud_rms={snap['audio_rms_dbfs']:.1f}dBFS rxq={len(self._rx_q)}/16 audq={aud_q_len}/24",
                level='DEBUG',
            )

        now_mono = time.monotonic()
        if (now_mono - self._log_hb_ts) >= 2.0:
            dt_hb = max(now_mono - self._log_hb_ts, 1e-6)
            rate_hb = (snap['blocks'] - self._log_hb_blocks) / dt_hb
            self._log_hb_ts = now_mono
            self._log_hb_blocks = snap['blocks']
            hb_lvl = 'WARN' if (self.dev is not None and snap['blocks'] >= 50 and rate_hb < 46.0) else 'INFO'
            self.log_event(
                'STAT',
                f"blk={snap['blocks']} rate={rate_hb:.1f}/s drops={snap['rx_drops']} "
                f"pwr={snap['est_rf_power_dbm']:+.1f}dBm C/N={snap['cnr_db']:.1f}dB "
                f"BW={snap['if_bw_hz']/1000.0:.0f}k NR=-{snap['nr_db']:.1f}dB AGC={snap['agc_db']:+.1f}dB "
                f"sq={'OPEN' if snap['squelch_open'] else 'MUTE'} spk={snap['audio_sink']} dc={meta.get('dc_mode', 'host_sw')}",
                level=hb_lvl,
            )

        if self.metrics_fh is not None and (snap['blocks'] % 10 == 0):
            rec = {k: snap[k] for k in (
                'blocks', 'est_rf_power_dbm', 'noise_floor_dbm', 'cnr_db', 'sinad_db',
                'snr_db', 'thd_pct', 'cfo_hz', 'afc_hz', 'quieting_db', 'env_coherence',
                'wave_score', 'wave_state', 'peak_dev_khz', 'pilot_db',
                'stereo_locked', 'squelch_open', 'rssi_db', 'hw_gain_db', 'udp_packets',
            )}
            rec['ts'] = time.time()
            self.metrics_fh.write(json.dumps(rec) + '\n')
            self.metrics_fh.flush()

        if self._telem_sock is not None and self._telem_dest is not None and (snap['blocks'] % 5 == 0):
            rf_s = snap['rf_psd_db'][::16] if len(snap['rf_psd_db']) else np.array([])
            mpx_s = snap['mpx_psd_db'][::8] if len(snap['mpx_psd_db']) else np.array([])
            aud_s = snap['aud_psd_db'][::8] if len(snap['aud_psd_db']) else np.array([])
            telem_pkt = {
                'ts': time.time(),
                'blocks': snap['blocks'],
                'freq_hz': self.freq_hz,
                'mode': self.mode,
                'rf_pwr_dbm': round(snap['est_rf_power_dbm'], 2),
                'noise_dbm': round(snap['noise_floor_dbm'], 2),
                'cnr_db': round(snap['cnr_db'], 2),
                'sinad_db': round(snap['sinad_db'], 2),
                'snr_db': round(snap['snr_db'], 2),
                'thd_pct': round(snap['thd_pct'], 3),
                'cfo_hz': round(snap['cfo_hz'], 1),
                'afc_hz': round(snap['afc_hz'], 1),
                'quieting_db': round(snap['quieting_db'], 1),
                'env_coherence': round(snap['env_coherence'], 3),
                'wave_score': round(snap['wave_score'], 3),
                'wave_state': snap['wave_state'],
                'peak_dev_khz': round(snap['peak_dev_khz'], 2),
                'pilot_db': round(snap['pilot_db'], 1),
                'stereo': snap['stereo_locked'],
                'squelch': snap['squelch_open'],
                'rssi_db': snap['rssi_db'],
                'hw_gain_db': snap['hw_gain_db'],
                'rf_psd': [round(float(v), 1) for v in rf_s],
                'mpx_psd': [round(float(v), 1) for v in mpx_s],
                'aud_psd': [round(float(v), 1) for v in aud_s],
            }
            try:
                self._telem_sock.sendto(json.dumps(telem_pkt).encode('utf-8'), self._telem_dest)
            except OSError:
                pass

    def start(self):
        self._stop.clear()
        if self.dev is not None:
            self._reader_thread = threading.Thread(target=self._reader_loop, daemon=True, name='IioReaderThread')
            self._reader_thread.start()
        self._thread = threading.Thread(target=self._run_loop, daemon=True, name='FmRxWorker')
        self._thread.start()

    def _run_loop(self):
        try:
            while not self._stop.is_set():
                self.step_once()
        except Exception as exc:
            self._error = str(exc)

    def snapshot(self) -> dict:
        with self._lock:
            return dict(self._latest)

    def stop_async(self):
        self._stop.set()
        if self.dev is not None:
            self.dev.cancel()
        with self._rx_cond:
            self._rx_cond.notify_all()

    def close(self):
        self.stop_async()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
            self._thread = None
        if self._reader_thread is not None:
            self._reader_thread.join(timeout=2.0)
            self._reader_thread = None
        if self.dev is not None:
            self.dev.close()
        if getattr(self, '_pl_dc_restore_uri', None):
            try:
                fmc.configure_pl_slot(self._pl_dc_restore_uri, mode='bypass')
                print('[fm-rx] PL dfe_rf restored to bypass (CTRL=0x00000083)', flush=True)
            except Exception as exc:
                print(f'[fm-rx] WARN: failed to restore PL bypass on exit: {exc}', file=sys.stderr, flush=True)
            self._pl_dc_restore_uri = None
        if self.udp_tx is not None:
            self.udp_tx.close()
        if self._telem_sock is not None:
            try:
                self._telem_sock.close()
            except OSError:
                pass
            self._telem_sock = None
        if self.local_audio is not None:
            self.local_audio.close()
        if self.wav_file is not None:
            self.wav_file.close()
        if self.metrics_fh is not None:
            self.metrics_fh.close()


def _launch_gui(engine: FmRxEngine, args: argparse.Namespace, stop_flag: dict) -> int:
    import fm_radio_ui as ui

    ui.auto_configure_qt_platform()
    from PyQt5 import QtCore, QtGui, QtWidgets

    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(sys.argv)
    ui.apply_dark_palette(app)

    win = QtWidgets.QMainWindow()
    src_desc = f'SIM {args.simulate_dbm:.1f} dBm' if args.simulate_dbm is not None else (args.rx_uri or f'ip:{args.rx_ip}')
    win.setWindowTitle(f'PlutoSky FM Radio RX & Voice DSP Analyzer [{src_desc}]')
    win.resize(1360, 860)

    def _request_quit():
        stop_flag['stop'] = True
        engine.stop_async()
        win.close()
        app.quit()

    orig_close = win.closeEvent

    def _on_close(evt):
        stop_flag['stop'] = True
        engine.stop_async()
        if orig_close:
            orig_close(evt)
        app.quit()

    win.closeEvent = _on_close
    QtWidgets.QShortcut(QtGui.QKeySequence('Ctrl+Q'), win, activated=_request_quit)

    central = QtWidgets.QWidget()
    win.setCentralWidget(central)
    root = QtWidgets.QVBoxLayout(central)
    root.setContentsMargins(10, 10, 10, 10)
    root.setSpacing(8)

    ribbon = ui.PipelineRibbon([
        ('S1', 'AD9361 Ethernet IQ', 0),
        ('S2', 'IF Filter & -80 dBm', 0),
        ('S3', 'FM Discrim & Blend', 1),
        ('S4', 'Voice DSP & Audio', 1),
    ])
    root.addWidget(ribbon)

    ctrl = QtWidgets.QHBoxLayout()
    ctrl.setSpacing(8)

    freq_spin = QtWidgets.QDoubleSpinBox()
    freq_spin.setRange(70.0, 6000.0)
    freq_spin.setDecimals(3)
    freq_spin.setSingleStep(0.1)
    freq_spin.setSuffix(' MHz')
    freq_spin.setValue(args.freq / 1e6)

    seek_dn_btn = QtWidgets.QPushButton('◀ Seek')
    seek_up_btn = QtWidgets.QPushButton('Seek ▶')
    scan_btn = QtWidgets.QPushButton('Scan Band')
    stations_cb = QtWidgets.QComboBox()
    stations_cb.setMinimumWidth(210)
    stations_cb.addItem('VOH / Local Presets (or Scan)', None)
    for mhz, name in KNOWN_FM_STATIONS_MHZ.items():
        stations_cb.addItem(f'{mhz:.2f} MHz ({name})', float(mhz * 1e6))

    mode_cb = QtWidgets.QComboBox()
    mode_cb.addItems(['wbfm', 'nbfm'])
    mode_cb.setCurrentText(args.mode)

    gmode_cb = QtWidgets.QComboBox()
    gmode_cb.addItems(['manual', 'slow_attack'])
    gmode_cb.setCurrentText(args.gain_mode)

    gain_spin = QtWidgets.QDoubleSpinBox()
    gain_spin.setRange(-3.0, 73.0)
    gain_spin.setSingleStep(1.0)
    gain_spin.setSuffix(' dB')
    gain_spin.setValue(args.rx_gain)

    sq_spin = QtWidgets.QDoubleSpinBox()
    sq_spin.setRange(-100.0, 40.0)
    sq_spin.setSingleStep(1.0)
    sq_spin.setSuffix(' dB C/N')
    sq_spin.setValue(args.squelch_db)

    cal_spin = QtWidgets.QDoubleSpinBox()
    cal_spin.setRange(-40.0, 40.0)
    cal_spin.setDecimals(1)
    cal_spin.setSingleStep(0.5)
    cal_spin.setSuffix(' dB cal')
    cal_spin.setValue(args.cal_offset_db)

    mute_chk = QtWidgets.QCheckBox('Mute')
    mute_chk.setChecked(not args.local_audio)

    quit_btn = QtWidgets.QPushButton('Quit (Ctrl+Q)')
    quit_btn.setStyleSheet(
        'QPushButton { background:#7f1d1d; color:#fee2e2; border:1px solid #ef4444; '
        'border-radius:5px; padding:4px 10px; font-weight:700; }'
        'QPushButton:hover { background:#991b1b; }'
    )
    quit_btn.clicked.connect(_request_quit)

    for lbl, w in [
        ('Freq:', freq_spin),
    ]:
        ql = QtWidgets.QLabel(lbl)
        ql.setStyleSheet('color:#94a3b8; font-weight:600;')
        ctrl.addWidget(ql)
        ctrl.addWidget(w)
    ctrl.addWidget(seek_dn_btn)
    ctrl.addWidget(seek_up_btn)
    ctrl.addWidget(scan_btn)
    ctrl.addWidget(stations_cb)
    for lbl, w in [
        ('Mode:', mode_cb), ('AGC:', gmode_cb),
        ('RX Gain:', gain_spin), ('Squelch:', sq_spin), ('Cal:', cal_spin),
    ]:
        ql = QtWidgets.QLabel(lbl)
        ql.setStyleSheet('color:#94a3b8; font-weight:600;')
        ctrl.addWidget(ql)
        ctrl.addWidget(w)
    ctrl.addWidget(mute_chk)
    ctrl.addStretch(1)
    ctrl.addWidget(quit_btn)
    root.addLayout(ctrl)

    # Row 2: Voice Enhancement & DSP Method Controls
    dsp_bar = QtWidgets.QHBoxLayout()
    dsp_bar.setSpacing(8)

    ifbw_cb = QtWidgets.QComboBox()
    ifbw_cb.addItems(['auto', '220k', '150k', '110k', '16k', '12.5k'])
    ifbw_cb.setCurrentText(engine.if_bw_label if engine.if_bw_label in ('auto', '220k', '150k', '110k', '16k', '12.5k') else 'auto')

    st_cb = QtWidgets.QComboBox()
    st_cb.addItems(['auto_blend', 'stereo', 'mono'])
    st_cb.setCurrentText(engine.stereo_mode)

    eq_cb = QtWidgets.QComboBox()
    eq_cb.addItems(['voice', 'warm', 'flat'])
    eq_cb.setCurrentText(engine.audio_dsp.profile)

    nr_chk = QtWidgets.QCheckBox('Spectral NR')
    nr_chk.setChecked(engine.audio_dsp.nr_enabled)

    blank_chk = QtWidgets.QCheckBox('Click Blanker')
    blank_chk.setChecked(engine.demod.blanker_enabled)

    agc_chk = QtWidgets.QCheckBox('Audio AGC')
    agc_chk.setChecked(engine.audio_dsp.agc_enabled)

    notch_chk = QtWidgets.QCheckBox('19k Notch')
    notch_chk.setChecked(engine.demod.pilot_notch)

    afc_chk = QtWidgets.QCheckBox('AFC')
    afc_chk.setChecked(engine.demod.afc_enabled)

    vol_spin = QtWidgets.QSpinBox()
    vol_spin.setRange(0, 250)
    vol_spin.setSingleStep(10)
    vol_spin.setSuffix('%')
    vol_spin.setValue(int(round(engine.audio_dsp.volume * 100.0)))

    for lbl, w in [('IF BW:', ifbw_cb), ('Stereo:', st_cb), ('Voice EQ:', eq_cb)]:
        ql = QtWidgets.QLabel(lbl)
        ql.setStyleSheet('color:#93c5fd; font-weight:600;')
        dsp_bar.addWidget(ql)
        dsp_bar.addWidget(w)
    for chk in (nr_chk, blank_chk, agc_chk, notch_chk, afc_chk):
        dsp_bar.addWidget(chk)
    vol_lbl = QtWidgets.QLabel('Vol:')
    vol_lbl.setStyleSheet('color:#93c5fd; font-weight:600;')
    dsp_bar.addWidget(vol_lbl)
    dsp_bar.addWidget(vol_spin)
    dsp_bar.addStretch(1)
    root.addLayout(dsp_bar)

    def _apply_controls():
        engine.update_params(
            freq_hz=freq_spin.value() * 1e6,
            mode=mode_cb.currentText(),
            rx_gain_db=gain_spin.value(),
            gain_mode=gmode_cb.currentText(),
            squelch_db=sq_spin.value(),
            cal_offset_db=cal_spin.value(),
            stereo_mode=st_cb.currentText(),
            if_bw=ifbw_cb.currentText(),
            pilot_notch=notch_chk.isChecked(),
            blanker=blank_chk.isChecked(),
            afc_enabled=afc_chk.isChecked(),
            audio_profile=eq_cb.currentText(),
            nr_enabled=nr_chk.isChecked(),
            agc_enabled=agc_chk.isChecked(),
            volume=vol_spin.value() / 100.0,
            muted=mute_chk.isChecked(),
        )

    scan_state = {'busy': False, 'stations': None, 'seek_hit': None, 'status': None}

    def _set_scan_busy(busy: bool):
        scan_state['busy'] = busy
        for b in (seek_dn_btn, seek_up_btn, scan_btn):
            b.setEnabled(not busy)

    def _start_scan():
        if scan_state['busy']:
            return
        _set_scan_busy(True)
        stations_cb.clear()
        stations_cb.addItem('Scanning FM band...')

        def _worker():
            try:
                hits = engine.scan_band(
                    start_hz=float(args.scan_start),
                    stop_hz=float(args.scan_stop),
                    step_hz=float(args.scan_step),
                    min_cnr_db=float(args.scan_min_cnr),
                    include_spurs=bool(args.include_spurs),
                )
                scan_state['stations'] = hits
            except Exception as exc:
                scan_state['status'] = f'Scan error: {exc}'
                scan_state['stations'] = []

        threading.Thread(target=_worker, daemon=True, name='FmBandScan').start()

    def _start_seek(direction: int):
        if scan_state['busy']:
            return
        _set_scan_busy(True)

        def _worker():
            try:
                hit = engine.seek_station(
                    direction=direction,
                    start_hz=float(args.scan_start),
                    stop_hz=float(args.scan_stop),
                    step_hz=float(args.scan_step),
                    min_cnr_db=float(args.scan_min_cnr),
                    include_spurs=bool(args.include_spurs),
                )
                scan_state['seek_hit'] = hit if hit is not None else False
            except Exception as exc:
                scan_state['status'] = f'Seek error: {exc}'
                scan_state['seek_hit'] = False

        threading.Thread(target=_worker, daemon=True, name='FmBandSeek').start()

    def _on_station_selected(_idx: int):
        data = stations_cb.currentData()
        if data is not None:
            freq_spin.setValue(float(data) / 1e6)

    seek_dn_btn.clicked.connect(lambda: _start_seek(-1))
    seek_up_btn.clicked.connect(lambda: _start_seek(1))
    scan_btn.clicked.connect(_start_scan)
    stations_cb.currentIndexChanged.connect(_on_station_selected)

    freq_spin.valueChanged.connect(lambda _v: _apply_controls())
    mode_cb.currentTextChanged.connect(lambda _v: _apply_controls())
    gmode_cb.currentTextChanged.connect(lambda _v: _apply_controls())
    gain_spin.valueChanged.connect(lambda _v: _apply_controls())
    sq_spin.valueChanged.connect(lambda _v: _apply_controls())
    cal_spin.valueChanged.connect(lambda _v: _apply_controls())
    ifbw_cb.currentTextChanged.connect(lambda _v: _apply_controls())
    st_cb.currentTextChanged.connect(lambda _v: _apply_controls())
    eq_cb.currentTextChanged.connect(lambda _v: _apply_controls())
    nr_chk.stateChanged.connect(lambda _v: _apply_controls())
    blank_chk.stateChanged.connect(lambda _v: _apply_controls())
    agc_chk.stateChanged.connect(lambda _v: _apply_controls())
    notch_chk.stateChanged.connect(lambda _v: _apply_controls())
    afc_chk.stateChanged.connect(lambda _v: _apply_controls())
    vol_spin.valueChanged.connect(lambda _v: _apply_controls())
    mute_chk.stateChanged.connect(lambda _v: _apply_controls())

    cards_row = QtWidgets.QHBoxLayout()
    card_rf = ui.StageCard('S1/S2: RF Power, Wave Lock & -80 dBm', [
        'Est. RF Power', 'Noise / IF BW', 'RF C/N / RSSI', 'Wave Lock', 'RX Gain / AFC',
    ], with_bar=True)
    card_fm = ui.StageCard('S3: Discriminator, Blanker & Blend', [
        'Mode / De-emph', 'Peak / RMS Dev', '19 kHz Pilot', 'Stereo Blend', 'Blanker / Squelch',
    ])
    card_aud = ui.StageCard('S4: Voice DSP, SINAD & Audio', [
        '1 kHz SINAD', 'Voice EQ / NR', 'Audio AGC / THD', '12/20 dB Gate', 'Speaker / UDP',
    ], with_bar=True)
    cards_row.addWidget(card_rf, 1)
    cards_row.addWidget(card_fm, 1)
    cards_row.addWidget(card_aud, 1)
    root.addLayout(cards_row)

    tabs = QtWidgets.QTabWidget()
    tabs.setStyleSheet('QTabWidget::pane { border:1px solid #263244; }')
    ribbon.stage_clicked.connect(tabs.setCurrentIndex)

    tab_rf = QtWidgets.QWidget()
    grid_rf = QtWidgets.QGridLayout(tab_rf)
    plt_rf = ui.FastCurveCanvas(
        'Stage S1/S2: Low-IF Spectrum (±240 kHz @ 480 kSPS)',
        'Offset (kHz)',
        y_range=(-115.0, -5.0),
        markers_x=[(0.0, 'Target FC', '#22c55e'), (-100.0, '-100k', '#475569'), (100.0, '+100k', '#475569')],
    )
    plt_iq = ui.IqPhasorCanvas('Stage S2: Channel I/Q Phasor Circle')
    grid_rf.addWidget(plt_rf, 0, 0, 1, 2)
    grid_rf.addWidget(plt_iq, 0, 2, 1, 1)
    tabs.addTab(tab_rf, 'RF Spectrum & I/Q Phasor')

    tab_mpx = QtWidgets.QWidget()
    grid_mpx = QtWidgets.QGridLayout(tab_mpx)
    plt_mpx = ui.FastCurveCanvas(
        'Stage S3: FM Demodulator MPX Spectrum (0..65 kHz)',
        'Baseband Frequency (kHz)',
        y_range=(-100.0, 0.0),
        markers_x=[(15.0, 'L+R', '#38bdf8'), (19.0, '19k Pilot', '#f59e0b'), (38.0, '38k L-R', '#a855f7')],
    )
    plt_aud_spec = ui.FastCurveCanvas(
        'Stage S4: Audio Spectrum & 1 kHz SINAD Floor (0..16 kHz)',
        'Audio Frequency (kHz)',
        y_range=(-100.0, 0.0),
        markers_x=[(1.0, '1 kHz Tone', '#22c55e'), (15.0, '15 kHz', '#475569')],
    )
    plt_aud_time = ui.FastCurveCanvas(
        'Stage S4: Demodulated L/R Audio Waveform',
        'Time (ms)',
        y_range=(-1.0, 1.0),
    )
    grid_mpx.addWidget(plt_mpx, 0, 0)
    grid_mpx.addWidget(plt_aud_spec, 0, 1)
    grid_mpx.addWidget(plt_aud_time, 1, 0, 1, 2)
    tabs.addTab(tab_mpx, 'MPX Stereo & 1 kHz SINAD Scope')

    log_console = ui.LogConsoleWidget(initial_level=getattr(args, 'log_level', 'INFO'))
    tabs.addTab(log_console, 'Log Console & dmesg')

    def _fetch_board_dmesg():
        rx_uri = getattr(args, 'rx_uri', '') or f'ip:{args.rx_ip}'
        if engine.dev is None:
            engine.log_event('DMESG', 'Offline simulator active; no PlutoSky hardware connected.', level='INFO')
            return
        engine.log_event('DMESG', f'Querying board dmesg & PL CSRs on {rx_uri} ...', level='INFO')

        def _worker():
            try:
                lines = fmc.fetch_board_dmesg(rx_uri, lines=60)
                for ln in lines:
                    low = ln.lower()
                    lvl = 'WARN' if any(w in low for w in ('fault', 'error', 'downshift', 'failed')) else 'INFO'
                    engine.log_event('DMESG', ln, level=lvl)
            except Exception as exc:
                engine.log_event('DMESG', f'dmesg fetch failed: {exc}', level='ERROR')

        threading.Thread(target=_worker, daemon=True, name='FmBoardDmesg').start()

    def _fetch_audio_diag():
        engine.log_event('AUDIO', 'Inspecting PipeWire streams (pw-top -b -n 2) ...', level='INFO')

        def _worker():
            try:
                out = subprocess.check_output(['timeout', '2', 'pw-top', '-b', '-n', '2'], text=True, stderr=subprocess.STDOUT)
                found = False
                for ln in out.splitlines():
                    if any(tok in ln for tok in ('QUANT', 'paplay', 'pw-play', 'alsa_output')):
                        engine.log_event('AUDIO', ln.strip(), level='INFO')
                        found = True
                if not found:
                    engine.log_event('AUDIO', 'No active PipeWire audio streams found.', level='WARN')
            except Exception as exc:
                engine.log_event('AUDIO', f'pw-top check failed: {exc}', level='ERROR')

        threading.Thread(target=_worker, daemon=True, name='FmAudioDiag').start()

    log_console.dmesg_requested.connect(_fetch_board_dmesg)
    log_console.audio_diag_requested.connect(_fetch_audio_diag)
    log_console.level_changed.connect(engine.set_log_level)

    root.addWidget(tabs, 1)

    def _tick():
        if stop_flag['stop']:
            _request_quit()
            return
        s = engine.snapshot()
        pwr = s['est_rf_power_dbm']
        cnr = s['cnr_db']
        sinad_val = s['sinad_db']
        sq = s['squelch_open']

        if scan_state['stations'] is not None:
            hits = scan_state['stations']
            scan_state['stations'] = None
            _set_scan_busy(False)
            stations_cb.blockSignals(True)
            stations_cb.clear()
            if not hits:
                stations_cb.addItem(scan_state['status'] or 'No FM stations found', None)
            else:
                stations_cb.addItem(f'Stations ({len(hits)} found)', None)
                for st in hits:
                    tag = _station_tag(st['freq_hz'])
                    tag_str = f' ({tag})' if tag else ''
                    lbl = (
                        f"{st['freq_hz'] / 1e6:.2f} MHz{tag_str} | "
                        f"C/N {st['cnr_db']:.0f} dB | "
                        f"Q {st['quieting_db']:.0f} dB [{st['wave_state']}]"
                    )
                    stations_cb.addItem(lbl, float(st['freq_hz']))
            stations_cb.blockSignals(False)
            scan_state['status'] = None

        if scan_state['seek_hit'] is not None:
            hit = scan_state['seek_hit']
            scan_state['seek_hit'] = None
            _set_scan_busy(False)
            if isinstance(hit, dict):
                freq_spin.blockSignals(True)
                freq_spin.setValue(float(hit['freq_hz']) / 1e6)
                freq_spin.blockSignals(False)

        ribbon.set_stage('S1', f"{freq_spin.value():.2f} MHz | Gain {s['hw_gain_db']:.0f} dB", 'ok')
        w_state = s.get('wave_state', 'NO SIGNAL')
        s2_lvl = 'ok' if w_state == 'LOCKED' else ('warn' if w_state in ('WEAK', 'CW/SPUR') else 'bad')
        ribbon.set_stage('S2', f"{pwr:+.1f} dBm | {w_state} {cnr:.1f} dB", s2_lvl)
        st_lbl = f"STEREO {s['stereo_blend_pct']:.0f}%" if s['stereo_locked'] else 'MONO'
        ribbon.set_stage('S3', f"{st_lbl} | Dev {s['peak_dev_khz']:.1f} kHz", 'ok' if sq else 'warn')
        ribbon.set_stage('S4', f"{engine.audio_dsp.profile.upper()} | SINAD {sinad_val:.1f} dB", 'ok' if sinad_val >= 12.0 or engine.audio_dsp.nr_enabled else 'warn')

        w_col = '#22c55e' if w_state == 'LOCKED' else ('#f59e0b' if w_state in ('WEAK', 'CW/SPUR') else '#ef4444')
        rssi_str = f"{s['rssi_db']:.1f} dB" if s['rssi_db'] is not None else 'Sim'
        card_rf.set_value('Est. RF Power', f"{pwr:+.2f} dBm", '#22c55e' if pwr >= -95.0 else '#f59e0b')
        card_rf.set_value('Noise / IF BW', f"{s['noise_floor_dbm']:+.1f} dBm / {s['if_bw_hz']/1000.0:.0f} kHz")
        card_rf.set_value('RF C/N / RSSI', f"{cnr:.2f} dB | {rssi_str}")
        card_rf.set_value('Wave Lock', f"{w_state} ({s['wave_score']:.0f}% | Q {s['quieting_db']:.1f} dB)", w_col)
        card_rf.set_value('RX Gain / AFC', f"{s['hw_gain_db']:.1f} dB | {s['cfo_hz']:+.0f} Hz (AFC {s['afc_hz']:+.0f})")
        card_rf.set_bar((pwr + 120.0) / 80.0, f"{pwr:+.1f} dBm", '#22c55e' if pwr >= -95.0 else '#f59e0b')

        card_fm.set_value('Mode / De-emph', f"{engine.mode.upper()} / {int(engine.deemph_s * 1e6)} us")
        card_fm.set_value('Peak / RMS Dev', f"{s['peak_dev_khz']:.2f} / {s['rms_dev_khz']:.2f} kHz")
        card_fm.set_value('19 kHz Pilot', f"{s['pilot_db']:.1f} dBc ({'LOCK' if s['stereo_locked'] else 'NONE'})")
        card_fm.set_value('Stereo Blend', f"{engine.stereo_mode} ({s['stereo_blend_pct']:.0f}%)")
        card_fm.set_value('Blanker / Squelch', f"{s['blanked_spikes']} spk | {'OPEN' if sq else 'MUTE'}", '#22c55e' if sq else '#ef4444')

        card_aud.set_value('1 kHz SINAD', f"{sinad_val:.2f} dB (SNR {s['snr_db']:.1f} dB)", '#22c55e' if sinad_val >= 12.0 else '#f59e0b')
        card_aud.set_value('Voice EQ / NR', f"{engine.audio_dsp.profile} | NR -{s['nr_db']:.1f} dB")
        card_aud.set_value('Audio AGC / THD', f"{s['agc_db']:+.1f} dB | THD {s['thd_pct']:.2f}%")
        card_aud.set_value('12/20 dB Gate', f"{'12dB OK' if sinad_val >= 12.0 else '<12dB'} / {'20dB OK' if sinad_val >= 20.0 else '<20dB'}")
        sink_str = s.get('audio_sink', 'off')
        aud_col = '#22c55e' if ('ON' in sink_str or bool(args.udp_audio_dest)) else '#f59e0b'
        card_aud.set_value('Speaker / UDP', f"{sink_str} | UDP {args.udp_audio_dest or 'off'} ({s['udp_packets']})", aud_col)
        card_aud.set_bar(sinad_val / 50.0, f"SINAD {sinad_val:.1f} dB", '#22c55e' if sinad_val >= 12.0 else '#ef4444')

        tab_idx = tabs.currentIndex()
        if tab_idx == 0:
            if len(s['rf_freqs_khz']) > 1:
                plt_rf.set_traces([(s['rf_freqs_khz'], s['rf_psd_db'], '#38bdf8')])
            if len(s['iq_ch']) > 1:
                plt_iq.set_iq(s['iq_ch'])
        elif tab_idx == 1:
            if len(s['mpx_freqs_khz']) > 1:
                plt_mpx.set_traces([(s['mpx_freqs_khz'], s['mpx_psd_db'], '#f59e0b')])
            if len(s['aud_freqs_khz']) > 1:
                plt_aud_spec.set_traces([(s['aud_freqs_khz'], s['aud_psd_db'], '#22c55e')])
            sc = s['audio_scope']
            if len(sc) > 1:
                tms = np.arange(len(sc), dtype=np.float32) * (1000.0 / float(fmc.AUDIO_SAMPLE_RATE))
                plt_aud_time.set_traces([(tms, sc[:, 0], '#38bdf8'), (tms, sc[:, 1], '#f472b6')])
        log_recs = engine.drain_log_records()
        if log_recs:
            log_console.append_records(log_recs)

    win._tick_gui = _tick
    timer = QtCore.QTimer(win)
    timer.timeout.connect(_tick)
    timer.start(100)

    if args.duration > 0:
        QtCore.QTimer.singleShot(int(args.duration * 1000), _request_quit)
    if getattr(args, 'scan', False):
        QtCore.QTimer.singleShot(150, _start_scan)

    _sig_notifier, _sig_cleanup = ui.install_qt_signal_wakeup(_request_quit)
    win.show()
    print('[fm-rx] GUI ready', flush=True)
    try:
        rc = app.exec_()
    finally:
        timer.stop()
        _sig_cleanup()
    return rc


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description='PlutoSky FM Radio Receiver (Ethernet libiio + UDP Audio + SINAD)')
    p.add_argument('--rx-uri', default='', help='PlutoSky RX IIO URI (default from RX_URI / bench.env)')
    p.add_argument('--rx-ip', default=fmc.DEFAULT_RX_IP, help='PlutoSky RX IP when --rx-uri is unset')
    p.add_argument('--freq', type=float, default=100.0e6, help='Target RF center frequency in Hz (default 100.0e6)')
    p.add_argument('--mode', choices=['wbfm', 'nbfm'], default='wbfm', help='FM demodulator mode')
    p.add_argument('--rx-gain', type=float, default=50.0, help='AD9361 RX manual gain in dB (default 50 dB)')
    p.add_argument('--gain-mode', choices=['manual', 'slow_attack'], default='manual', help='AD9361 RX AGC mode')
    p.add_argument('--lo-offset', type=float, default=fmc.DEFAULT_LO_OFFSET_HZ, help='Low-IF offset in Hz to dodge DC spike')
    p.add_argument('--deemph', type=float, default=50e-6, help='De-emphasis time constant in s (50e-6 EU, 75e-6 US, 0 off)')
    p.add_argument('--stereo', dest='stereo', action='store_true', default=True, help='Enable 19/38 kHz stereo MPX decode')
    p.add_argument('--mono', dest='stereo', action='store_false', help='Force mono decode')
    p.add_argument('--stereo-mode', choices=['auto_blend', 'stereo', 'mono'], default='auto_blend', help='Stereo MPX blending mode')
    p.add_argument('--if-bw', default='auto', help='IF channel filter bandwidth (auto, 220k, 150k, 110k, 16k, 12.5k)')
    p.add_argument('--voice-enhance', action='store_true', help='Enable Voice EQ, Spectral NR, Click Blanker, and Audio AGC')
    p.add_argument('--audio-profile', choices=['flat', 'voice', 'warm'], default=None, help='Post-demod audio EQ profile')
    p.add_argument('--nr', dest='nr', action='store_true', default=None, help='Enable STFT spectral voice noise reduction')
    p.add_argument('--no-nr', dest='nr', action='store_false', help='Disable STFT noise reduction')
    p.add_argument('--blanker', dest='blanker', action='store_true', default=None, help='Enable FM threshold click blanker')
    p.add_argument('--no-blanker', dest='blanker', action='store_false', help='Disable click blanker')
    p.add_argument('--audio-agc', dest='audio_agc', action='store_true', default=None, help='Enable RMS voice audio AGC')
    p.add_argument('--no-audio-agc', dest='audio_agc', action='store_false', help='Disable audio AGC')
    p.add_argument('--pilot-notch', dest='pilot_notch', action='store_true', default=True, help='Enable 19 kHz pilot notch filter')
    p.add_argument('--no-pilot-notch', dest='pilot_notch', action='store_false', help='Disable 19 kHz pilot notch filter')
    p.add_argument('--afc', dest='afc', action='store_true', default=True, help='Enable digital fine AFC tracking loop')
    p.add_argument('--no-afc', dest='afc', action='store_false', help='Disable digital fine AFC tracking loop')
    p.add_argument('--scan', action='store_true', help='Scan FM band and list active modulated FM stations')
    p.add_argument('--scan-start', type=float, default=87.5e6, help='Band scan start frequency (Hz)')
    p.add_argument('--scan-stop', type=float, default=108.0e6, help='Band scan stop frequency (Hz)')
    p.add_argument('--scan-step', type=float, default=100_000.0, help='Band scan grid step (Hz)')
    p.add_argument('--scan-min-cnr', type=float, default=8.0, help='Minimum RF C/N threshold for band scan (dB)')
    p.add_argument('--include-spurs', action='store_true', help='Include unmodulated CW spurs in scan results')
    p.add_argument('--simulate-band', action='store_true', help='Use multi-station offline FM band simulator (with CW spur)')
    p.add_argument('--volume', type=float, default=1.0, help='Audio output volume scale (0.0..2.5)')
    p.add_argument('--squelch-db', type=float, default=6.0, help='Channel C/N squelch threshold in dB (-100 disables)')
    p.add_argument('--cal-offset-db', type=float, default=fmc.DEFAULT_CAL_OFFSET_DB, help='SMA 0 dBFS power calibration offset (dB)')
    p.add_argument('--test-tone-hz', type=float, default=1000.0, help='Reference tone frequency for SINAD meter (Hz)')
    p.add_argument('--udp-audio-dest', default='', help='Stream 48 kHz stereo PCM over Ethernet UDP to HOST:PORT')
    p.add_argument('--udp-format', choices=['raw', 'fmau'], default='raw', help='UDP payload format (raw=s16le ffplay compatible)')
    p.add_argument('--udp-telemetry-dest', default='', help='Stream JSON RF/MPX/SINAD telemetry over UDP to HOST:PORT (for Phase-2 Zig UI)')
    p.add_argument('--local-audio', dest='local_audio', action='store_true', default=None, help='Play audio via host speaker')
    p.add_argument('--no-local-audio', dest='local_audio', action='store_false', help='Disable local host speaker playback')
    p.add_argument('--wav-out', default='', help='Optional 48 kHz stereo WAV output file')
    p.add_argument('--metrics-json', default='', help='Write periodic JSONL telemetry to PATH')
    p.add_argument('--simulate-dbm', type=float, default=None, help='Offline calibrated thermal-noise RF sim at INPUT_DBM (e.g. -80)')
    p.add_argument('--sim-source', choices=['tone', 'demo', 'voice'], default='tone', help='Simulated TX audio source')
    p.add_argument('--sim-stereo', action='store_true', help='Enable stereo MPX in offline simulator')
    p.add_argument('--ensure-pl-bypass', action='store_true', help='Reset custom FPGA slot (0x43C00000) to bypass via SSH')
    p.add_argument('--pl-dc-blocker', action='store_true', help='Enable dfe_rf hardware RX DC blocker on start (CTRL=0x66) and restore bypass (0x83) on exit')
    p.add_argument('--pl-dc-shift', type=int, default=6, help='dfe_rf RX_DC_SHIFT exponent (4..14, default 6 -> 5.97 kHz @ 2.4 MSPS)')
    p.add_argument('--log-level', choices=['TRACE', 'DEBUG', 'INFO', 'WARN', 'ERROR'], default='INFO', help='GUI/runtime log verbosity level')
    p.add_argument('--headless', action='store_true', help='Run CLI telemetry without PyQt5 GUI')
    p.add_argument('--duration', type=float, default=0.0, help='Stop cleanly after N seconds (0=infinite)')
    return p


def _resolve_dsp_defaults(args: argparse.Namespace):
    interactive_voice = (not args.headless) and not (args.simulate_dbm is not None and args.sim_source == 'tone')
    use_voice = bool(args.voice_enhance or interactive_voice)
    if args.audio_profile is None:
        args.audio_profile = 'voice' if use_voice else 'flat'
    if args.nr is None:
        args.nr = bool(use_voice)
    if args.blanker is None:
        args.blanker = bool(use_voice)
    if args.audio_agc is None:
        args.audio_agc = bool(use_voice)
    if not args.stereo:
        args.stereo_mode = 'mono'


def main(argv=None) -> int:
    stop_flag = {'stop': False}

    def _on_sig(_signum, _frame):
        stop_flag['stop'] = True

    signal.signal(signal.SIGINT, _on_sig)
    signal.signal(signal.SIGTERM, _on_sig)

    args = build_parser().parse_args(argv)
    _resolve_dsp_defaults(args)
    if args.local_audio is None:
        args.local_audio = (not args.headless) and (os.environ.get('QT_QPA_PLATFORM') != 'offscreen')

    engine = FmRxEngine(args)

    if args.scan and args.headless:
        try:
            stations = engine.scan_band(
                start_hz=float(args.scan_start),
                stop_hz=float(args.scan_stop),
                step_hz=float(args.scan_step),
                min_cnr_db=float(args.scan_min_cnr),
                include_spurs=bool(args.include_spurs),
            )
            print(
                f"[fm-rx] Band scan {args.scan_start / 1e6:.2f}-{args.scan_stop / 1e6:.2f} MHz "
                f"found {len(stations)} station(s):",
                flush=True,
            )
            for st in stations:
                tag = _station_tag(st['freq_hz'])
                tag_str = f' [{tag}]' if tag else ''
                print(
                    f"  {st['freq_hz'] / 1e6:7.2f} MHz{tag_str:<19s} | state={st['wave_state']:<9s} | "
                    f"pwr={st['est_rf_power_dbm']:+6.2f} dBm | C/N={st['cnr_db']:5.1f} dB | "
                    f"Q={st['quieting_db']:5.1f} dB | env={st['env_coherence']:.2f} | "
                    f"score={st['wave_score']:.0f}%",
                    flush=True,
                )
            return 0
        finally:
            engine.close()

    engine.start()
    try:
        if args.headless:
            spk_init = engine.local_audio.status_label() if engine.local_audio else 'off'
            if not args.local_audio:
                print(f'[fm-rx] Audio speaker: {spk_init} (pass --local-audio in --headless mode to play on host speaker)', flush=True)
            else:
                print(f'[fm-rx] Audio speaker: {spk_init}', flush=True)
            t0 = time.monotonic()
            last_print = 0.0
            while not stop_flag['stop']:
                if engine._error:
                    print(f'[fm-rx] ERROR: {engine._error}', file=sys.stderr)
                    return 1
                now = time.monotonic()
                if (now - last_print) >= 0.5:
                    s = engine.snapshot()
                    print(
                        f"[fm-rx] blocks={s['blocks']:4d} drops={s['rx_drops']} rf_pwr={s['est_rf_power_dbm']:+6.2f} dBm "
                        f"noise={s['noise_floor_dbm']:+6.2f} dBm C/N={s['cnr_db']:5.1f} dB "
                        f"SINAD={s['sinad_db']:5.1f} dB dev={s['peak_dev_khz']:5.1f} kHz "
                        f"eq={engine.audio_dsp.profile} nr=-{s['nr_db']:.1f}dB "
                        f"sq={'OPEN' if s['squelch_open'] else 'MUTE'} spk={s['audio_sink']} udp_pkts={s['udp_packets']}",
                        flush=True,
                    )
                    last_print = now
                if args.duration > 0 and (now - t0) >= args.duration:
                    break
                time.sleep(0.05)
            return 0
        return _launch_gui(engine, args, stop_flag)
    finally:
        engine.close()


if __name__ == '__main__':
    raise SystemExit(main())
