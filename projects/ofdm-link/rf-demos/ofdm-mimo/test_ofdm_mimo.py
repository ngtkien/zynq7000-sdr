#!/usr/bin/env python3
"""Offline unit and waveform cross-check tests for ofdm_mimo_host."""
import math
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

import numpy as np

MIMO_DIR = Path(__file__).resolve().parent
OFDM_LINK_DIR = MIMO_DIR.parents[1]
OCTAVE_DIR = OFDM_LINK_DIR / 'sim' / 'octave'

if str(MIMO_DIR) not in sys.path:
    sys.path.insert(0, str(MIMO_DIR))

import ofdm_mimo_host as mh


class TestLazyImportAndCsrs(unittest.TestCase):
    def test_import_is_lazy_without_gcc_or_libiio(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            env = {'PATH': '/bin:/usr/bin', 'HOME': tmpdir, 'XDG_CACHE_HOME': tmpdir}
            code = (
                'import sys, ctypes.util; '
                'ctypes.util.find_library = lambda *a: None; '
                f'sys.path.insert(0, {str(MIMO_DIR)!r}); '
                'import ofdm_mimo_host; '
                'assert ofdm_mimo_host._PHY_MOD is None; '
                'assert ofdm_mimo_host._IIO is None'
            )
            subprocess.check_call([sys.executable, '-c', code], env=env)

    def test_csr_helpers_and_mailbox_roundtrip(self):
        self.assertEqual(mh.encode_mimo_ctrl(mh.MIMO_MODE_SISO), 0x00)
        self.assertEqual(mh.encode_mimo_ctrl(mh.MIMO_MODE_MRC_1X2, rx1_dc_en=True, rx1_iq_en=True), 0x0D)
        self.assertEqual(mh.encode_mimo_ctrl(mh.MIMO_MODE_ALAMOUTI), 0x02)
        with self.assertRaises(ValueError):
            mh.encode_mimo_ctrl(3)

        snr = mh.decode_mimo_snr_status((0x0200 << 16) | 0x1234)
        self.assertEqual(snr['mrc_gain_q8'], 0x0200)
        self.assertAlmostEqual(snr['mrc_gain_db'], 10.0 * math.log10(2.0), places=5)
        self.assertEqual(snr['ch1_h_pwr_avg'], 0x1234)

        payload = b'PlutoMIMO-PhaseD3-OK!'
        regs = {
            mh.ADDR_VERSION: mh.VERSION_OFDM_RX_MIMO,
            mh.ADDR_OFDM_CTRL: 0x00000905,
            mh.ADDR_OFDM_MIMO_CTRL: 0x00000001,
            mh.ADDR_OFDM_MIMO_SNR: (0x01F0 << 16) | 0x0800,
            mh.ADDR_OFDM_RX1_PWR: 0x00012345,
            mh.ADDR_PKT_FIFO_STATUS: (1 << 31) | (0x9 << 24) | (1 << 20) | len(payload),
        }
        padded = payload + b'\x00' * ((-len(payload)) % 4)
        for idx in range(len(padded) // 4):
            regs[mh.ADDR_MAILBOX_BASE + idx * 4] = int.from_bytes(padded[idx * 4:(idx + 1) * 4], 'little')

        popped = []

        def rd(addr):
            return regs.get(addr, 0)

        def wr(addr, val):
            if addr == mh.ADDR_PKT_FIFO_STATUS and (val & 1):
                popped.append(val)
                regs[addr] &= ~(0x7 << 20)
            else:
                regs[addr] = val

        sess = object.__new__(mh.PlutoMimoSession)
        ctrl = sess.configure_mimo_csr(
            wr, rd, mimo_mode=mh.MIMO_MODE_ALAMOUTI, rx1_dc_en=True, research_256qam_en=True
        )
        self.assertEqual(ctrl, 0x06)
        self.assertEqual(regs[mh.ADDR_OFDM_CTRL], 0x00001905)
        pkt = sess.read_mailbox_packet(rd, wr)
        self.assertIsNotNone(pkt)
        self.assertTrue(pkt['fcs_ok'])
        self.assertEqual(pkt['rate_code'], 0x9)
        self.assertEqual(pkt['psdu'], payload)
        self.assertEqual(len(popped), 1)
        self.assertIsNone(sess.read_mailbox_packet(rd, wr))


class TestMimoWaveformsAndRefDecode(unittest.TestCase):
    def test_1x2_mrc_recovers_notched_ch0(self):
        rng = np.random.default_rng(7)
        payload = bytes((i * 13 + 9) & 0xFF for i in range(140))
        wf, _, _, _ = mh.build_tx_1x2(payload, rate=24, with_fcs=True, peak_lsb=1200.0)
        # Dual deep notch + weak ch0 vs clean 2-tap ch1
        h0 = 0.22 * np.convolve([1.0, -0.98 * np.exp(1j * 1.1)], [1.0, -0.98 * np.exp(-1j * 1.1)])
        h1 = np.array([1.1, 0, 0, 0, 0.85 * np.exp(-1j * 1.3)], dtype=np.complex64)
        rx0 = np.convolve(wf, h0)[:len(wf)]
        rx1 = np.convolve(wf, h1)[:len(wf)]
        # Add AWGN (wf RMS ~ 0.112; sigma=0.008 -> ~20 dB on ch1 while notched+weak ch0 fails)
        sigma = 0.008
        n0 = (rng.normal(0, sigma, len(wf)) + 1j * rng.normal(0, sigma, len(wf))).astype(np.complex64)
        n1 = (rng.normal(0, sigma, len(wf)) + 1j * rng.normal(0, sigma, len(wf))).astype(np.complex64)
        rx0_n = rx0 + n0
        rx1_n = rx1 + n1
        phy = mh._get_phy()
        siso = phy.decode_gated_frame(rx0_n * 512.0, pre_ltf_samples=192, cfo_comp_done=True)
        self.assertFalse(siso['fcs_ok'])
        mrc = mh.decode_1x2_mrc(rx0_n, rx1_n, pre_ltf_samples=192)
        self.assertTrue(mrc['fcs_ok'])
        self.assertEqual(mrc['rate'], 24)
        self.assertEqual(mrc['psdu'][:-4], payload)

    def test_video_packet_phase_tracking(self):
        payload = bytes((i * 17 + 9) & 255 for i in range(1148))
        tx0, tx1, *_ = mh.build_tx_2x2_alamouti(payload, rate=6)
        for offset in (-276, 190, 276):
            rot = np.exp(2j * np.pi * offset * np.arange(len(tx0)) / 2_500_000)
            # Direct cables with residual gain/phase mismatch and small leakage.
            r0 = (tx0 + .02j * tx1) * rot
            r1 = (.75j * tx1 + .01 * tx0) * rot
            res = mh.decode_2x2_alamouti(r0, r1, 192, track_phase=True)
            self.assertTrue(res and res['service_ok'] and res['fcs_ok'])
            self.assertEqual(res['payload'], payload)

    def test_2x2_alamouti_preamble_and_multipath_decode(self):
        phy = mh._get_phy()
        h00 = np.array([1.0, 0, 0, 0.65 * np.exp(1j * 0.4)], dtype=np.complex64)
        h01 = np.array([1.0, 0, 0.65 * np.exp(-1j * 1.1)], dtype=np.complex64)
        h10 = np.array([1.0, 0, 0, 0, 0.60 * np.exp(1j * 1.7)], dtype=np.complex64)
        h11 = np.array([1.0, 0.60 * np.exp(-1j * 2.2)], dtype=np.complex64)

        for mbps in (6, 12, 24, 36, 48, 54):
            payload = bytes((i * 17 + mbps) & 0xFF for i in range(132))
            tx0, tx1, i16_0, i16_1, nsym_tx, psdu_len = mh.build_tx_2x2_alamouti(
                payload, rate=mbps, with_fcs=True, peak_lsb=1200.0
            )
            self.assertEqual(nsym_tx % 2, 0)
            self.assertEqual(psdu_len, len(payload) + 4)
            self.assertEqual(i16_0.shape, (len(tx0), 2))
            self.assertEqual(i16_1.shape, (len(tx1), 2))

            # Verify orthogonal LTF structure [L, L; L, -L] at pre=160+32=192
            np.testing.assert_allclose(tx0[192:256], tx0[272:336], atol=1e-5)
            np.testing.assert_allclose(tx1[192:256], -tx1[272:336], atol=1e-5)
            # Verify 4-sample STF CSD on tx1
            np.testing.assert_allclose(tx1[:156], tx0[4:160], atol=1e-5)

            rx0 = np.convolve(tx0, h00)[:len(tx0)] + np.convolve(tx1, h01)[:len(tx0)]
            rx1 = np.convolve(tx0, h10)[:len(tx0)] + np.convolve(tx1, h11)[:len(tx0)]
            # LTF1 starts at STF(160) + gi2(32) = 192
            res = mh.decode_2x2_alamouti(rx0, rx1, pre_ltf_samples=192)
            self.assertIsNotNone(res, f'decode_2x2_alamouti returned None at {mbps} Mbps')
            self.assertTrue(res['fcs_ok'], f'FCS failed at {mbps} Mbps: {res}')
            self.assertEqual(res['rate'], mbps)
            self.assertEqual(res['psdu'][:-4], payload)
            # Verify CRC-32 matches
            expected_crc = zlib.crc32(payload) & 0xFFFFFFFF
            self.assertEqual(int.from_bytes(res['psdu'][-4:], 'little'), expected_crc)
            _ = phy


if __name__ == '__main__':
    unittest.main()
