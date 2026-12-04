"""Offline unit tests for qpsk_file_proto (no GNU Radio required)."""

import json
import os
import random
import struct
import sys
import tempfile
import unittest
from pathlib import Path

QPSK_FILE_DIR = (
    Path(__file__).resolve().parents[2] / "rf-demos" / "qpsk-file-transfer"
)
if str(QPSK_FILE_DIR) not in sys.path:
    sys.path.insert(0, str(QPSK_FILE_DIR))

import qpsk_file_proto as proto


def _flip_byte_in_all_copies(
    frame: bytes,
    offset_in_unit: int,
    xor_mask: int = 0xFF,
    preamble_len: int = len(proto.DEFAULT_PREAMBLE),
    payload_data_len: int = proto.DEFAULT_PAYLOAD_DATA_LEN,
    repet: int = proto.DEFAULT_REPET,
) -> bytes:
    """Corrupt the same byte offset in every repetition copy of a packed frame."""
    unit_len = proto.unit_byte_len(payload_data_len)
    buf = bytearray(frame)
    for r in range(repet):
        idx = preamble_len + r * unit_len + offset_in_unit
        buf[idx] ^= xor_mask
    return bytes(buf)


class QpskFileProtoTests(unittest.TestCase):
    def test_importable_without_gnuradio(self):
        saved = sys.modules.get("gnuradio")
        sys.modules["gnuradio"] = None  # type: ignore[assignment]
        try:
            framer = proto.QpskFileFramer()
            deframer = proto.QpskFileDeframer()
            self.assertEqual(
                len(framer.build_debug_frame()),
                proto.frame_byte_len(),
            )
            self.assertFalse(deframer.file_complete)
        finally:
            if saved is None:
                sys.modules.pop("gnuradio", None)
            else:
                sys.modules["gnuradio"] = saved

    def test_roundtrip_and_zero_runs_with_disk_output(self):
        payload = (
            b"HDR-"
            + b"\x00" * 300
            + bytes(range(256))
            + b"\x00" * 70
            + b"-END"
        )
        framer = proto.QpskFileFramer(n_zero_frame=3, repet=3)
        wire = framer.build_debug_frame() * 2 + framer.build_frames_from_bytes(payload)

        with tempfile.TemporaryDirectory() as tmpdir:
            out_path = os.path.join(tmpdir, "out.bin")
            deframer = proto.QpskFileDeframer(output_path=out_path)
            deframer.start()
            # Feed in irregular chunks to exercise buffer carry-over.
            step = 53
            for i in range(0, len(wire), step):
                deframer.feed_bytes(wire[i : i + step])
            deframer.stop()

            self.assertTrue(deframer.file_complete)
            self.assertTrue(deframer.file_crc_ok)
            self.assertEqual(deframer.training_frames, 2)
            self.assertEqual(deframer.crc_failed_frames, 0)
            self.assertEqual(deframer.version_mismatch_frames, 0)
            self.assertEqual(deframer.decoded_data, payload)
            with open(out_path, "rb") as f:
                self.assertEqual(f.read(), payload)
            records = [
                json.loads(line)
                for line in Path(out_path + ".status.jsonl").read_text(encoding="utf-8").splitlines()
            ]
            self.assertTrue(any(r["event"] == "complete" and r["crc_ok"] for r in records))

    def test_duplicate_frames(self):
        payload = b"Duplicate-frame test payload! " * 10
        framer = proto.QpskFileFramer(n_zero_frame=2, repet=3, early_repeat_until=0)
        frames = framer.build_frame_list_from_bytes(payload)
        # Repeat every data frame twice.
        headers = frames[:2]
        data_frames = frames[2:]
        dup_stream = b"".join(headers) + b"".join(f + f for f in data_frames)

        deframer = proto.QpskFileDeframer()
        deframer.feed_bytes(dup_stream)

        self.assertTrue(deframer.file_complete)
        self.assertTrue(deframer.file_crc_ok)
        self.assertEqual(deframer.decoded_data, payload)
        # All frames except the last duplicate (ignored after file_complete) are counted.
        self.assertEqual(deframer.duplicates, len(data_frames) - 1)
        self.assertEqual(deframer.encoded_received, deframer.file_info_len)

    def test_corrupted_frame_rejected(self):
        payload = b"CRC rejection test " * 12
        framer = proto.QpskFileFramer(n_zero_frame=2, repet=3, early_repeat_until=0)
        frames = framer.build_frame_list_from_bytes(payload)

        # Corrupt frame sn=2 payload byte across all 3 repetition copies.
        bad_frame = _flip_byte_in_all_copies(frames[2], offset_in_unit=proto.FRAME_HEADER_LEN + 3)

        deframer = proto.QpskFileDeframer()
        deframer.feed_bytes(b"".join(frames[:2]) + bad_frame + b"".join(frames[3:]))

        self.assertFalse(deframer.file_complete)
        self.assertFalse(deframer.file_crc_ok)
        self.assertGreaterEqual(deframer.crc_failed_frames, 1)
        self.assertGreaterEqual(deframer.invalid_frames, 1)
        self.assertEqual(deframer.missing_sequences(), [2])

    def test_corrupted_copy_does_not_replace_good_copy(self):
        payload = b"Good copy must survive bad copy! " * 10
        framer = proto.QpskFileFramer(n_zero_frame=2, repet=3, early_repeat_until=0)
        frames = framer.build_frame_list_from_bytes(payload)
        headers = frames[:2]
        good_sn2 = frames[2]
        bad_sn2 = _flip_byte_in_all_copies(good_sn2, offset_in_unit=proto.FRAME_HEADER_LEN + 5)

        deframer = proto.QpskFileDeframer()
        # Deliver header + good sn=2, then corrupted sn=2, then remaining frames.
        deframer.feed_bytes(b"".join(headers) + good_sn2 + bad_sn2 + b"".join(frames[3:]))

        self.assertTrue(deframer.file_complete)
        self.assertTrue(deframer.file_crc_ok)
        self.assertEqual(deframer.decoded_data, payload)
        self.assertGreaterEqual(deframer.crc_failed_frames, 1)
        self.assertEqual(deframer.duplicates, 0)

    def test_corrupted_copy_cannot_overwrite_during_crc_failed_state(self):
        payload = b"Whole-file crc_failed protection test! " * 8
        framer = proto.QpskFileFramer(n_zero_frame=1, repet=3, early_repeat_until=0)
        frames = framer.build_frame_list_from_bytes(payload)
        header = frames[0]
        good_sn2 = frames[1]
        # Craft a valid-per-frame-CRC sn=3 with wrong data so whole-file CRC fails.
        wrong_sn3 = proto.pack_frame(sn=3, payload=b"X" * proto.DEFAULT_PAYLOAD_DATA_LEN)
        rest = frames[3:]

        deframer = proto.QpskFileDeframer()
        deframer.feed_bytes(header + good_sn2 + wrong_sn3 + b"".join(rest))
        self.assertEqual(deframer._state, "crc_failed")
        self.assertFalse(deframer.file_crc_ok)

        # Now feed a corrupted sn=2 (bad CRC): must be rejected and NOT overwrite good sn=2.
        bad_sn2 = _flip_byte_in_all_copies(good_sn2, offset_in_unit=proto.FRAME_HEADER_LEN + 1)
        deframer.feed_bytes(bad_sn2)
        self.assertGreaterEqual(deframer.crc_failed_frames, 1)

        # Repair sn=3 with the real sn=3 frame; good sn=2 must still be intact!
        deframer.feed_bytes(frames[2])
        self.assertTrue(deframer.file_complete)
        self.assertTrue(deframer.file_crc_ok)
        self.assertEqual(deframer.decoded_data, payload)

    def test_version_and_magic_mismatch_rejected(self):
        payload = b"Version check payload " * 6
        framer = proto.QpskFileFramer(n_zero_frame=1, repet=3, early_repeat_until=0)
        frames = framer.build_frame_list_from_bytes(payload)

        wrong_ver = proto.pack_frame(
            sn=2,
            payload=b"A" * proto.DEFAULT_PAYLOAD_DATA_LEN,
            version=0x01,
        )
        wrong_magic = proto.pack_frame(
            sn=2,
            payload=b"B" * proto.DEFAULT_PAYLOAD_DATA_LEN,
            magic=0x00,
        )

        deframer = proto.QpskFileDeframer()
        deframer.feed_bytes(frames[0] + wrong_ver + wrong_magic + b"".join(frames[2:]))

        self.assertFalse(deframer.file_complete)
        self.assertGreaterEqual(deframer.version_mismatch_frames, 2)
        self.assertGreaterEqual(deframer.invalid_frames, 2)
        self.assertEqual(deframer.missing_sequences(), [2])

    def test_out_of_order_frames(self):
        payload = bytes((i * 17 + 3) & 0xFF for i in range(420))
        framer = proto.QpskFileFramer(n_zero_frame=2, repet=3, early_repeat_until=0)
        frames = framer.build_frame_list_from_bytes(payload)
        headers = frames[:2]
        data_frames = list(frames[2:])
        rng = random.Random(42)
        rng.shuffle(data_frames)

        deframer = proto.QpskFileDeframer()
        deframer.feed_bytes(b"".join(headers + data_frames))

        self.assertTrue(deframer.file_complete)
        self.assertTrue(deframer.file_crc_ok)
        self.assertEqual(deframer.decoded_data, payload)

    def test_missing_frame_detection_and_recovery(self):
        payload = b"0123456789ABCDEF" * 18  # 288 bytes -> 8 data frames
        framer = proto.QpskFileFramer(n_zero_frame=1, repet=3, early_repeat_until=0)
        frames = framer.build_frame_list_from_bytes(payload)
        # Drop data frames sn=4 (index 3) and sn=7 (index 6).
        partial = frames[:3] + frames[4:6] + frames[7:]

        deframer = proto.QpskFileDeframer()
        deframer.feed_bytes(b"".join(partial))

        self.assertFalse(deframer.file_complete)
        self.assertEqual(deframer.missing_sequences(), [4, 7])
        self.assertEqual(deframer.expected_frames, 8)

        # Deliver missing frames later and verify completion.
        deframer.feed_bytes(frames[3] + frames[6])
        self.assertTrue(deframer.file_complete)
        self.assertTrue(deframer.file_crc_ok)
        self.assertEqual(deframer.missing_sequences(), [])
        self.assertEqual(deframer.decoded_data, payload)

    def test_truncated_frame_handling(self):
        payload = b"Truncated frame test payload! " * 6
        framer = proto.QpskFileFramer(n_zero_frame=1, repet=3, early_repeat_until=0)
        frames = framer.build_frame_list_from_bytes(payload)

        # Direct handle_frame_bits on truncated bit slice.
        deframer = proto.QpskFileDeframer()
        res = deframer.handle_frame_bits([0, 1] * 20)
        self.assertEqual(res, "truncated")
        self.assertEqual(deframer.truncated_frames, 1)

        # Stream ending mid-frame: buffered until flush_truncated() or remainder arrives.
        last_frame = frames[-1]
        cut = len(last_frame) - 17
        deframer = proto.QpskFileDeframer()
        deframer.feed_bytes(b"".join(frames[:-1]) + last_frame[:cut])
        self.assertFalse(deframer.file_complete)
        last_sn = proto.SN_DATA_START + deframer.expected_frames - 1
        self.assertEqual(deframer.missing_sequences(), [last_sn])

        # Flush detects truncated tail cleanly.
        self.assertEqual(deframer.flush_truncated(), 1)
        self.assertEqual(deframer.truncated_frames, 1)
        self.assertFalse(deframer.file_complete)

        # Retransmitting the complete final frame finishes the file.
        deframer.feed_bytes(last_frame)
        self.assertTrue(deframer.file_complete)
        self.assertTrue(deframer.file_crc_ok)
        self.assertEqual(deframer.decoded_data, payload)

    def test_majority_vote_recovers_single_copy_bit_error_and_burst_fallback(self):
        payload = b"Bit-error resilience check! " * 5
        framer = proto.QpskFileFramer(n_zero_frame=1, repet=3, early_repeat_until=0)
        frames = framer.build_frame_list_from_bytes(payload)
        unit_len = proto.unit_byte_len()
        pre_len = len(proto.DEFAULT_PREAMBLE)

        # Corrupt copy 0 and copy 1 at the exact same offset; copy 2 remains clean.
        corrupted = bytearray(frames[1])
        corrupted[pre_len + 8] ^= 0xFF
        corrupted[pre_len + unit_len + 8] ^= 0xFF

        deframer = proto.QpskFileDeframer()
        deframer.feed_bytes(frames[0] + bytes(corrupted) + b"".join(frames[2:]))
        self.assertTrue(deframer.file_complete)
        self.assertTrue(deframer.file_crc_ok)
        self.assertEqual(deframer.decoded_data, payload)

    def test_pure_python_fallback_without_numpy(self):
        payload = b"Pure Python without numpy! " * 6
        framer = proto.QpskFileFramer(n_zero_frame=1, repet=3, early_repeat_until=0)
        wire = framer.build_frames_from_bytes(payload)

        orig_np = proto._np
        proto._np = None
        try:
            deframer = proto.QpskFileDeframer()
            deframer.feed_bytes(wire)
            self.assertTrue(deframer.file_complete)
            self.assertTrue(deframer.file_crc_ok)
            self.assertEqual(deframer.decoded_data, payload)
        finally:
            proto._np = orig_np


if __name__ == "__main__":
    unittest.main()
