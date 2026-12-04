#!/usr/bin/env python3
"""Offline unit tests for OVID framing and GF(256) MDS erasure FEC in ofdm_live_video.py."""

import os
import random
import struct
import sys
import unittest
from pathlib import Path

OTA_DIR = Path(__file__).resolve().parents[2] / "rf-demos" / "ofdm-ota"
if str(OTA_DIR) not in sys.path:
    sys.path.insert(0, str(OTA_DIR))

import ofdm_live_video as ovid  # noqa: E402
import ofdm_phy_host as phy  # noqa: E402
import numpy as np  # noqa: E402


class TestOvidGf256Fec(unittest.TestCase):
    def _make_jpeg_blob(self, size: int, seed: int = 123) -> bytes:
        rng = random.Random(seed)
        # Synthetic JPEG-like bytes (SOI .. payload .. EOI)
        body = rng.randbytes(max(0, size - 4))
        return b"\xff\xd8" + body + b"\xff\xd9"

    def test_roundtrip_without_loss(self):
        jpeg = self._make_jpeg_blob(14500, seed=1)
        framed = ovid.encode_jpeg_frame_payload(jpeg)
        pkts = ovid.packetize_jpeg(framed, session_id=0x1234, frame_seq=7, use_fec=True)
        self.assertGreater(len(pkts), 1)
        for p in pkts:
            self.assertEqual(len(p), ovid.FIXED_VIDEO_PAYLOAD)

        rx = ovid.VideoFrameAssembler()
        got = None
        for p in pkts:
            res = rx.feed(p)
            if res is not None:
                got = res
                break
        self.assertIsNotNone(got)
        fseq, out_jpeg = got
        self.assertEqual(fseq, 7)
        self.assertEqual(out_jpeg, jpeg)
        self.assertEqual(rx.frames_ok, 1)
        self.assertEqual(rx.fec_recoveries, 0)

    def test_erasure_recovery_up_to_m_parity(self):
        jpeg = self._make_jpeg_blob(18000, seed=2)
        framed = ovid.encode_jpeg_frame_payload(jpeg)
        pkts = ovid.packetize_jpeg(framed, session_id=42, frame_seq=10, use_fec=True, fec_ratio=0.25)

        _, _, m_parity, _, _, _, _, k_cnt = ovid.OVID_HDR.unpack_from(pkts[0], 0)
        self.assertGreaterEqual(m_parity, 4)
        self.assertEqual(len(pkts), k_cnt + m_parity)

        # Drop the maximum recoverable number of data chunks (m_parity)
        rng = random.Random(99)
        drop_indices = set(rng.sample(range(k_cnt), m_parity))
        kept = [p for idx, p in enumerate(pkts) if idx not in drop_indices]
        rng.shuffle(kept)

        rx = ovid.VideoFrameAssembler()
        got = None
        for p in kept:
            res = rx.feed(p)
            if res is not None:
                got = res
                break
        self.assertIsNotNone(got)
        self.assertEqual(got, (10, jpeg))
        self.assertEqual(rx.frames_ok, 1)
        self.assertEqual(rx.fec_recoveries, m_parity)

    def test_too_many_erasures_cannot_assemble(self):
        jpeg = self._make_jpeg_blob(8000, seed=3)
        framed = ovid.encode_jpeg_frame_payload(jpeg)
        pkts = ovid.packetize_jpeg(framed, session_id=7, frame_seq=1, use_fec=True)
        _, _, m_parity, _, _, _, _, k_cnt = ovid.OVID_HDR.unpack_from(pkts[0], 0)

        # Keep fewer than k_cnt chunks total
        kept = pkts[: k_cnt - 1]
        rx = ovid.VideoFrameAssembler()
        for p in kept:
            self.assertIsNone(rx.feed(p))
        self.assertEqual(rx.frames_ok, 0)

    def test_corrupted_chunk_triggers_frame_crc_error(self):
        jpeg = self._make_jpeg_blob(5000, seed=4)
        framed = ovid.encode_jpeg_frame_payload(jpeg)
        pkts = ovid.packetize_jpeg(framed, session_id=9, frame_seq=3, use_fec=False)
        _, _, _, _, _, _, _, k_cnt = ovid.OVID_HDR.unpack_from(pkts[0], 0)
        self.assertGreaterEqual(k_cnt, 2)

        bad = bytearray(pkts[0])
        bad[-1] ^= 0xFF
        pkts[0] = bytes(bad)

        rx = ovid.VideoFrameAssembler()
        for p in pkts:
            res = rx.feed(p)
            self.assertIsNone(res)
        self.assertEqual(rx.frames_ok, 0)
        self.assertEqual(rx.frames_crc_err, 1)

    def test_session_change_and_duplicate_chunks(self):
        jpeg1 = self._make_jpeg_blob(3000, seed=5)
        jpeg2 = self._make_jpeg_blob(3500, seed=6)
        pkts1 = ovid.packetize_jpeg(ovid.encode_jpeg_frame_payload(jpeg1), session_id=1, frame_seq=5, use_fec=True)
        pkts2 = ovid.packetize_jpeg(ovid.encode_jpeg_frame_payload(jpeg2), session_id=2, frame_seq=0, use_fec=True)

        rx = ovid.VideoFrameAssembler()
        # Partial frame in session 1
        self.assertIsNone(rx.feed(pkts1[0]))
        # Duplicate chunk ignored
        self.assertIsNone(rx.feed(pkts1[0]))
        # New session resets state and allows frame_seq=0
        got = None
        for p in pkts2:
            res = rx.feed(p)
            if res is not None:
                got = res
                break
        self.assertEqual(got, (0, jpeg2))

    def test_invalid_headers_rejected(self):
        rx = ovid.VideoFrameAssembler()
        self.assertIsNone(rx.feed(b"BAD!" + b"\x00" * ovid.FIXED_VIDEO_PAYLOAD))
        self.assertIsNone(rx.feed(b"short"))
        bad_k = ovid.OVID_HDR.pack(ovid.OVID_MAGIC, ovid.OVID_DATA, 0, 1, 0, 0, 0, 129) + (b"\x00" * ovid.VIDEO_CHUNK_BYTES)
        self.assertIsNone(rx.feed(bad_k))

    def test_gf256_direct_encode_decode(self):
        rng = np.random.default_rng(77)
        k, m, nbytes = 12, 5, 1176
        data = rng.integers(0, 256, size=(k, nbytes), dtype=np.uint8)
        parity = phy.gf256_encode(data, m)
        self.assertEqual(parity.shape, (m, nbytes))

        # Mix data and parity rows (drop 5 data rows)
        ids = [0, 2, 4, 5, 7, 9, 11, 12, 13, 14, 15, 16]
        all_rows = np.vstack([data, parity])
        rx_mat = all_rows[ids]
        recovered = phy.gf256_decode(rx_mat, ids, k, m)
        np.testing.assert_array_equal(recovered, data)


if __name__ == "__main__":
    unittest.main()
