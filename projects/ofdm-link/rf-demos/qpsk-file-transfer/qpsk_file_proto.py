"""Pure-Python framing and deframing protocol for the QPSK file-transfer demo.

This module has no GNU Radio or PyQt5 dependencies so it can be imported and
unit-tested with plain Python.

Wire format (protocol v2):
    [preamble (8B default)] + repet * [frame_body]

Where each ``frame_body`` has layout (big-endian):
    - magic      (1B): 0x51 ('Q')
    - version    (1B): 0x02 (protocol v2)
    - seq_num    (4B): uint32 (0=debug, 1=file header, >=2=file data)
    - payload    (payload_data_len B, default 36)
    - crc32      (4B): uint32 CRC-32 over (magic + version + seq_num + payload)
"""

from __future__ import annotations

from dataclasses import dataclass
import json
import os
import struct
import time
import zlib
from typing import Iterable, Optional, Sequence

try:
    import numpy as _np
except ImportError:  # pragma: no cover - pure-Python fallback path
    _np = None

DEFAULT_PREAMBLE: tuple[int, ...] = (0xAC, 0xDD, 0xA4, 0xE2, 0xF2, 0x8C, 0x20, 0xFC)
DEFAULT_PAYLOAD_DATA_LEN: int = 36
DEFAULT_REPET: int = 3
DEFAULT_N_ZERO_FRAME: int = 3

FRAME_MAGIC: int = 0x51  # 'Q'
FRAME_VERSION: int = 0x02
FRAME_HEADER_FMT: str = ">BBI"
FRAME_HEADER_LEN: int = struct.calcsize(FRAME_HEADER_FMT)  # 6 bytes
FRAME_CRC_FMT: str = ">I"
FRAME_CRC_LEN: int = struct.calcsize(FRAME_CRC_FMT)  # 4 bytes

SN_DEBUG: int = 0
SN_HEADER: int = 1
SN_DATA_START: int = 2

MAX_FILE_SIZE: int = 512 * 1024 * 1024  # 512 MiB sanity cap


@dataclass(frozen=True)
class FrameDecodeResult:
    """Result of decoding and verifying one repetition-coded frame."""

    status: str  # 'ok', 'crc_error', 'version_mismatch', 'truncated'
    sn: Optional[int] = None
    payload: Optional[bytes] = None
    magic: Optional[int] = None
    version: Optional[int] = None


def unit_byte_len(payload_data_len: int = DEFAULT_PAYLOAD_DATA_LEN) -> int:
    """Return unrepeated frame-body length in bytes (header + payload + CRC32)."""
    if payload_data_len < 8:
        raise ValueError(f"payload_data_len must be >= 8, got {payload_data_len}")
    return FRAME_HEADER_LEN + payload_data_len + FRAME_CRC_LEN


def frame_byte_len(
    preamble_len: int = len(DEFAULT_PREAMBLE),
    payload_data_len: int = DEFAULT_PAYLOAD_DATA_LEN,
    repet: int = DEFAULT_REPET,
) -> int:
    """Return total on-wire frame length in bytes."""
    if preamble_len < 1:
        raise ValueError(f"preamble_len must be >= 1, got {preamble_len}")
    if repet < 1:
        raise ValueError(f"repet must be >= 1, got {repet}")
    return preamble_len + repet * unit_byte_len(payload_data_len)


def frame_bit_len(
    preamble_len: int = len(DEFAULT_PREAMBLE),
    payload_data_len: int = DEFAULT_PAYLOAD_DATA_LEN,
    repet: int = DEFAULT_REPET,
) -> int:
    """Return total on-wire frame length in bits."""
    return 8 * frame_byte_len(preamble_len, payload_data_len, repet)


def compute_frame_crc32(body_without_crc: bytes) -> int:
    """Compute unsigned 32-bit CRC-32 over header + payload."""
    return zlib.crc32(body_without_crc) & 0xFFFFFFFF


def encode_zero_runs(data: bytes) -> bytes:
    """Run-length encode zero bytes: 0x00 followed by 1-byte run count (1..255)."""
    out = bytearray()
    zero_num = 0
    for b in data:
        if b == 0:
            zero_num += 1
            if zero_num > 0xFF:
                out.append(0x00)
                out.append(0xFF)
                zero_num -= 0xFF
        else:
            if zero_num:
                out.append(0x00)
                out.append(zero_num)
                zero_num = 0
            out.append(b)
    if zero_num:
        out.append(0x00)
        out.append(zero_num)
    return bytes(out)


def decode_zero_runs(encoded: bytes) -> bytes:
    """Inverse of :func:`encode_zero_runs`."""
    out = bytearray()
    i = 0
    n = len(encoded)
    while i < n:
        value = encoded[i]
        i += 1
        if value:
            out.append(value)
        else:
            if i == n:
                raise ValueError("incomplete zero run")
            out.extend(bytes(encoded[i]))
            i += 1
    return bytes(out)


def bytes_to_bits(data: bytes) -> list[int]:
    """Unpack bytes into MSB-first 0/1 bit list."""
    return [(b >> shift) & 1 for b in data for shift in range(7, -1, -1)]


def bits_to_bytes(bits: Sequence[int]) -> bytes:
    """Pack MSB-first 0/1 bits into bytes (length must be a multiple of 8)."""
    if len(bits) % 8 != 0:
        raise ValueError(f"bit length {len(bits)} is not a multiple of 8")
    out = bytearray(len(bits) // 8)
    for idx in range(0, len(bits), 8):
        val = 0
        for b in bits[idx : idx + 8]:
            val = (val << 1) | (int(b) & 1)
        out[idx // 8] = val
    return bytes(out)


def pack_frame(
    sn: int,
    payload: bytes,
    preamble: Sequence[int] = DEFAULT_PREAMBLE,
    payload_data_len: int = DEFAULT_PAYLOAD_DATA_LEN,
    repet: int = DEFAULT_REPET,
    magic: int = FRAME_MAGIC,
    version: int = FRAME_VERSION,
) -> bytes:
    """Build one wire-format v2 frame with header/version bytes and CRC-32."""
    if not (0 <= sn <= 0xFFFFFFFF):
        raise ValueError(f"sequence number out of uint32 range: {sn}")
    if len(payload) != payload_data_len:
        raise ValueError(
            f"payload length {len(payload)} does not match payload_data_len={payload_data_len}"
        )
    if repet < 1:
        raise ValueError(f"repet must be >= 1, got {repet}")

    header_and_payload = struct.pack(FRAME_HEADER_FMT, magic & 0xFF, version & 0xFF, sn) + payload
    crc = compute_frame_crc32(header_and_payload)
    unit = header_and_payload + struct.pack(FRAME_CRC_FMT, crc)
    return bytes(preamble) + unit * repet


def build_debug_payload(payload_data_len: int = DEFAULT_PAYLOAD_DATA_LEN) -> bytes:
    """Return deterministic payload bytes for debug/training frames (sn=0)."""
    return bytes(x & 0xFF for x in range(payload_data_len))


def build_header_payload(
    encoded_len: int,
    encoded_crc: int,
    raw_len: Optional[int] = None,
    raw_crc: Optional[int] = None,
    payload_data_len: int = DEFAULT_PAYLOAD_DATA_LEN,
) -> bytes:
    """Build payload bytes for a file-header frame (sn=1)."""
    if payload_data_len < 8:
        raise ValueError(f"payload_data_len must be >= 8, got {payload_data_len}")
    if payload_data_len >= 16 and raw_len is not None and raw_crc is not None:
        head = struct.pack(">IIII", encoded_len, encoded_crc, raw_len, raw_crc)
    else:
        head = struct.pack(">II", encoded_len, encoded_crc)
    return head + b"\x55" * (payload_data_len - len(head))


def _parse_frame_unit(
    unit: bytes,
    payload_data_len: int,
    expected_magic: int = FRAME_MAGIC,
    expected_version: int = FRAME_VERSION,
) -> FrameDecodeResult:
    """Validate header/version bytes and CRC-32 of a single unrepeated frame body."""
    expected_len = unit_byte_len(payload_data_len)
    if len(unit) < expected_len:
        return FrameDecodeResult(status="truncated")

    magic, version, sn = struct.unpack(FRAME_HEADER_FMT, unit[:FRAME_HEADER_LEN])
    if magic != expected_magic or version != expected_version:
        return FrameDecodeResult(
            status="version_mismatch",
            sn=sn,
            magic=magic,
            version=version,
        )

    body_end = FRAME_HEADER_LEN + payload_data_len
    rx_crc, = struct.unpack(FRAME_CRC_FMT, unit[body_end : body_end + FRAME_CRC_LEN])
    calc_crc = compute_frame_crc32(unit[:body_end])
    if rx_crc != calc_crc:
        return FrameDecodeResult(
            status="crc_error",
            sn=sn,
            magic=magic,
            version=version,
        )

    return FrameDecodeResult(
        status="ok",
        sn=sn,
        payload=unit[FRAME_HEADER_LEN:body_end],
        magic=magic,
        version=version,
    )


def decode_frame_bits(
    frame_bits: Sequence[int],
    preamble_len: int = len(DEFAULT_PREAMBLE),
    payload_data_len: int = DEFAULT_PAYLOAD_DATA_LEN,
    repet: int = DEFAULT_REPET,
    expected_magic: int = FRAME_MAGIC,
    expected_version: int = FRAME_VERSION,
) -> FrameDecodeResult:
    """Decode one frame from bits using repetition majority voting + per-frame CRC.

    If majority voting fails CRC (for example due to a burst hitting two copies),
    each individual repetition copy is also checked; a copy is accepted only if
    its header/version bytes AND CRC-32 both pass.
    """
    needed_bits = frame_bit_len(preamble_len, payload_data_len, repet)
    if len(frame_bits) < needed_bits:
        return FrameDecodeResult(status="truncated")

    u_bytes = unit_byte_len(payload_data_len)
    u_bits = u_bytes * 8
    pre_bits = preamble_len * 8
    body_bits = frame_bits[pre_bits:needed_bits]

    if _np is not None and isinstance(body_bits, _np.ndarray):
        arr = (body_bits.astype(_np.uint8) & 1).reshape(repet, u_bits)
        voted_bytes = _np.packbits((arr.sum(axis=0) * 2 >= repet).astype(_np.uint8)).tobytes()
        majority_res = _parse_frame_unit(
            voted_bytes, payload_data_len, expected_magic, expected_version
        )
        if majority_res.status == "ok" or repet == 1:
            return majority_res
        for r in range(repet):
            copy_bytes = _np.packbits(arr[r]).tobytes()
            res = _parse_frame_unit(
                copy_bytes, payload_data_len, expected_magic, expected_version
            )
            if res.status == "ok":
                return res
        return majority_res

    bits_list = [int(b) & 1 for b in body_bits]
    voted = [
        1 if sum(bits_list[r * u_bits + j] for r in range(repet)) * 2 >= repet else 0
        for j in range(u_bits)
    ]
    majority_res = _parse_frame_unit(
        bits_to_bytes(voted), payload_data_len, expected_magic, expected_version
    )
    if majority_res.status == "ok" or repet == 1:
        return majority_res

    for r in range(repet):
        copy_bits = bits_list[r * u_bits : (r + 1) * u_bits]
        res = _parse_frame_unit(
            bits_to_bytes(copy_bits), payload_data_len, expected_magic, expected_version
        )
        if res.status == "ok":
            return res
    return majority_res


class QpskFileFramer:
    """Pure-Python QPSK file framer producing v2 frames with per-frame CRC-32."""

    def __init__(
        self,
        preamble: Iterable[int] = DEFAULT_PREAMBLE,
        payload_data_len: int = DEFAULT_PAYLOAD_DATA_LEN,
        n_zero_frame: int = DEFAULT_N_ZERO_FRAME,
        repet: int = DEFAULT_REPET,
        early_repeat_until: int = 10,
    ) -> None:
        self.preamble = [int(b) & 0xFF for b in preamble]
        self.payload_data_len = int(payload_data_len)
        self.n_zero_frame = int(n_zero_frame)
        self.repet = int(repet)
        self.early_repeat_until = int(early_repeat_until)
        if self.payload_data_len < 8:
            raise ValueError(f"payload_data_len must be >= 8, got {self.payload_data_len}")
        if self.repet < 1:
            raise ValueError(f"repet must be >= 1, got {self.repet}")

    def build_debug_frame(self) -> bytes:
        """Build one sn=0 debug/training frame."""
        return pack_frame(
            sn=SN_DEBUG,
            payload=build_debug_payload(self.payload_data_len),
            preamble=self.preamble,
            payload_data_len=self.payload_data_len,
            repet=self.repet,
        )

    def build_frame_list_from_bytes(self, file_data: bytes) -> list[bytes]:
        """Encode ``file_data`` into an ordered list of v2 wire frames."""
        raw_len = len(file_data)
        raw_crc = zlib.crc32(file_data) & 0xFFFFFFFF
        encoded = encode_zero_runs(file_data)
        encoded_len = len(encoded)
        encoded_crc = zlib.crc32(encoded) & 0xFFFFFFFF

        frames: list[bytes] = []
        header_payload = build_header_payload(
            encoded_len=encoded_len,
            encoded_crc=encoded_crc,
            raw_len=raw_len,
            raw_crc=raw_crc,
            payload_data_len=self.payload_data_len,
        )
        for _ in range(self.n_zero_frame):
            frames.append(
                pack_frame(
                    sn=SN_HEADER,
                    payload=header_payload,
                    preamble=self.preamble,
                    payload_data_len=self.payload_data_len,
                    repet=self.repet,
                )
            )

        sn = SN_DATA_START
        for offset in range(0, encoded_len, self.payload_data_len):
            chunk = encoded[offset : offset + self.payload_data_len]
            if len(chunk) < self.payload_data_len:
                chunk = chunk + b"\x00" * (self.payload_data_len - len(chunk))
            frame = pack_frame(
                sn=sn,
                payload=chunk,
                preamble=self.preamble,
                payload_data_len=self.payload_data_len,
                repet=self.repet,
            )
            frames.append(frame)
            if sn < self.early_repeat_until and offset + self.payload_data_len <= encoded_len:
                frames.append(frame)
            sn += 1
        return frames

    def build_frames_from_bytes(self, file_data: bytes) -> bytes:
        """Encode ``file_data`` into concatenated v2 wire frame bytes."""
        return b"".join(self.build_frame_list_from_bytes(file_data))

    def build_frames_from_file(self, file_path: str) -> bytes:
        """Read ``file_path`` and encode it into concatenated v2 wire frame bytes."""
        with open(file_path, "rb") as f:
            return self.build_frames_from_bytes(f.read())


class QpskFileDeframer:
    """Pure-Python QPSK file deframer with per-frame CRC-32 and whole-file verification."""

    def __init__(
        self,
        preamble: Iterable[int] = DEFAULT_PREAMBLE,
        payload_data_len: int = DEFAULT_PAYLOAD_DATA_LEN,
        risks: float = 0.1,
        repet: int = DEFAULT_REPET,
        output_path: Optional[str] = None,
        status_log_path: Optional[str] = None,
    ) -> None:
        self.preamble = [int(b) & 0xFF for b in preamble]
        self.payload_data_len = int(payload_data_len)
        self.repet = int(repet)
        self.risks = float(risks)
        self._output_path = os.path.abspath(output_path) if output_path else None
        self._status_log_path = status_log_path
        self._log = None
        self._configure_geometry()
        self.reset()

    def _configure_geometry(self) -> None:
        self._pre_bits_list = bytes_to_bits(bytes(self.preamble))
        self._pre_bits = len(self._pre_bits_list)
        self._frame_bits = frame_bit_len(
            len(self.preamble), self.payload_data_len, self.repet
        )
        self._threshold = self._pre_bits * (1.0 - 2.0 * self.risks) - 1e-9
        if _np is not None:
            self._pre_arr = _np.array(self._pre_bits_list, dtype=_np.uint8)
            self._pattern = self._pre_arr.astype(_np.int16) * 2 - 1
        else:
            self._pre_arr = None
            self._pattern = [1 if b else -1 for b in self._pre_bits_list]

    def reconfigure(
        self,
        preamble: Optional[Iterable[int]] = None,
        payload_data_len: Optional[int] = None,
        repet: Optional[int] = None,
        risks: Optional[float] = None,
    ) -> None:
        """Update framing geometry parameters."""
        if preamble is not None:
            self.preamble = [int(b) & 0xFF for b in preamble]
        if payload_data_len is not None:
            self.payload_data_len = int(payload_data_len)
        if repet is not None:
            self.repet = int(repet)
        if risks is not None:
            self.risks = float(risks)
        self._configure_geometry()

    def reset(self) -> None:
        """Reset receiver state for a new capture."""
        self._buffer = _np.empty(0, dtype=_np.uint8) if _np is not None else []
        self._frames: dict[int, bytes] = {}
        self._frame_crc_ok: dict[int, bool] = {}
        self._active_header_key: Optional[tuple[int, int, Optional[int], Optional[int]]] = None
        self.header_received = False
        self.file_info_len = 0
        self.file_info_crc = 0
        self.raw_file_len: Optional[int] = None
        self.raw_file_crc: Optional[int] = None
        self.encoded_received = 0
        self.file_complete = False
        self.file_crc_ok = False
        self.decoded_data: Optional[bytes] = None
        self.encoded_crc = 0
        self.total_file_frame_num = 0
        self.duplicates = 0
        self.invalid_frames = 0
        self.crc_failed_frames = 0
        self.version_mismatch_frames = 0
        self.truncated_frames = 0
        self.max_sequence = 1
        self.expected_frames = 0
        self.crc_attempts = 0
        self.training_frames = 0
        self._state = "waiting"
        self._last_status = 0.0
        self._last_data = 0.0
        self._status = "Waiting for debug frames and file header"

    def start(self, output_path: Optional[str] = None, status_log_path: Optional[str] = None) -> None:
        """Start logging session and reset state."""
        if output_path is not None:
            self._output_path = os.path.abspath(output_path)
        if status_log_path is not None:
            self._status_log_path = status_log_path
        elif self._output_path and self._status_log_path is None:
            self._status_log_path = self._output_path + ".status.jsonl"
        self.reset()
        if self._log:
            self._log.close()
            self._log = None
        if self._status_log_path:
            self._log = open(self._status_log_path, "w", encoding="utf-8")
        self.publish("start", True)

    def stop(self) -> None:
        """Flush final status and close status log if open."""
        self.publish("stop", True)
        if self._log:
            self._log.close()
            self._log = None

    def get_status(self) -> str:
        """Return latest human-readable status line."""
        return self._status

    def progress(self) -> float:
        """Return transfer progress percentage in [0.0, 100.0]."""
        if self.file_complete and self.file_crc_ok:
            return 100.0
        if not self.header_received or not self.file_info_len:
            return 0.0
        return min(99.9, 100.0 * self.encoded_received / self.file_info_len)

    def missing_sequences(self) -> list[int]:
        """Return sorted list of missing data frame sequence numbers."""
        if not self.header_received:
            return []
        return [
            sn
            for sn in range(SN_DATA_START, SN_DATA_START + self.expected_frames)
            if sn not in self._frames
        ]

    def publish(self, event: str = "receiving", force: bool = False) -> None:
        """Update status string and optionally write a status log record."""
        now = time.monotonic()
        if not force and now - self._last_status < 1.0:
            return
        self._last_status = now
        gaps = max(0, self.max_sequence - 1 - len(self._frames))
        remaining = max(0, self.expected_frames - len(self._frames))
        if self._state == "complete":
            label = "Reception complete, CRC OK"
        elif self._state == "crc_failed":
            label = "CRC failed, send again from TX"
        elif self._state == "save_failed":
            label = "CRC OK but saving failed: close the file in other programs and send again"
        elif self._state == "receiving":
            idle = self._last_data and now - self._last_data > 3.0
            label = "No new file frames yet" if idle else "Receiving"
        elif self.header_received:
            label = "File header received, waiting for data frames"
        elif self.training_frames:
            label = "Debug frames OK, waiting for the file"
        else:
            label = "Waiting for debug frames and file header"

        self._status = (
            f"{label} | Frames {len(self._frames)}/{self.expected_frames} "
            f"| Sequence gaps {gaps} | Missing {remaining} "
            f"| Duplicates {self.duplicates} | CRC drops {self.crc_failed_frames}"
        )
        record = dict(
            event=event,
            state=self._state,
            progress=round(self.progress(), 6),
            encoded_received=self.encoded_received,
            encoded_total=self.file_info_len,
            unique_frames=len(self._frames),
            expected_frames=self.expected_frames,
            missing_so_far=gaps,
            not_received_frames=remaining,
            duplicate_frames=self.duplicates,
            invalid_frames=self.invalid_frames,
            crc_failed_frames=self.crc_failed_frames,
            version_mismatch_frames=self.version_mismatch_frames,
            truncated_frames=self.truncated_frames,
            training_frames=self.training_frames,
            crc_ok=self.file_crc_ok,
            crc_attempts=self.crc_attempts,
            expected_crc32=f"{self.file_info_crc:08x}",
            received_crc32=f"{self.encoded_crc:08x}",
            output_file=self._output_path or "",
        )
        if self._log:
            self._log.write(json.dumps(record, ensure_ascii=False) + "\n")
            self._log.flush()
        if force and self._output_path:
            print("[QPSK RX] " + self._status, flush=True)

    def _commit_header(
        self,
        encoded_len: int,
        encoded_crc: int,
        raw_len: Optional[int],
        raw_crc: Optional[int],
    ) -> None:
        header_key = (encoded_len, encoded_crc, raw_len, raw_crc)
        if (
            self.header_received
            and self._active_header_key == header_key
            and self._state == "receiving"
        ):
            # Repeated header copy for the already-active transfer; preserve collected frames.
            return

        self._active_header_key = header_key
        self.header_received = True
        self._frames = {}
        self._frame_crc_ok = {}
        self.file_info_len = encoded_len
        self.file_info_crc = encoded_crc
        self.raw_file_len = raw_len
        self.raw_file_crc = raw_crc
        self.expected_frames = (
            (encoded_len + self.payload_data_len - 1) // self.payload_data_len
            if encoded_len > 0
            else 0
        )
        self.encoded_received = 0
        self.max_sequence = 1
        self.file_complete = False
        self.file_crc_ok = False
        self.decoded_data = None
        self.encoded_crc = 0
        self.crc_attempts = 0
        self.duplicates = 0
        self.total_file_frame_num = 0
        self._state = "receiving"
        self.publish("file_header", True)
        if self.expected_frames == 0:
            self._finish()

    def _finish(self) -> None:
        self.crc_attempts += 1
        encoded = b"".join(
            self._frames[n] for n in range(SN_DATA_START, SN_DATA_START + self.expected_frames)
        )
        self.encoded_crc = zlib.crc32(encoded) & 0xFFFFFFFF
        if len(encoded) != self.file_info_len or self.encoded_crc != self.file_info_crc:
            self.file_complete = False
            self.file_crc_ok = False
            self._state = "crc_failed"
            self.publish("crc_failed", True)
            return

        try:
            decoded = decode_zero_runs(encoded)
        except ValueError:
            self.file_complete = False
            self.file_crc_ok = False
            self._state = "crc_failed"
            self.publish("invalid_zero_run", True)
            return

        if self.raw_file_len is not None and len(decoded) != self.raw_file_len:
            self.file_complete = False
            self.file_crc_ok = False
            self._state = "crc_failed"
            self.publish("size_mismatch", True)
            return
        if (
            self.raw_file_crc is not None
            and (zlib.crc32(decoded) & 0xFFFFFFFF) != self.raw_file_crc
        ):
            self.file_complete = False
            self.file_crc_ok = False
            self._state = "crc_failed"
            self.publish("raw_crc_failed", True)
            return

        self.decoded_data = decoded
        if self._output_path:
            temporary = self._output_path + ".part"
            try:
                with open(temporary, "wb") as f:
                    f.write(decoded)
                os.replace(temporary, self._output_path)
            except OSError as exc:
                self._state = "save_failed"
                self.publish("save_failed", True)
                print("[QPSK RX] " + str(exc), flush=True)
                return

        self.file_crc_ok = True
        self.file_complete = True
        self._state = "complete"
        self.publish("complete", True)

    def handle_frame_bits(self, frame_bits: Sequence[int]) -> str:
        """Decode and process a single candidate frame's bits.

        Returns one of: ``'ok'``, ``'crc_error'``, ``'version_mismatch'``,
        ``'truncated'``, or ``'invalid'``.
        """
        res = decode_frame_bits(
            frame_bits,
            preamble_len=len(self.preamble),
            payload_data_len=self.payload_data_len,
            repet=self.repet,
        )
        if res.status == "truncated":
            self.truncated_frames += 1
            self.invalid_frames += 1
            return "truncated"
        if res.status == "version_mismatch":
            self.version_mismatch_frames += 1
            self.invalid_frames += 1
            return "version_mismatch"
        if res.status == "crc_error":
            self.crc_failed_frames += 1
            self.invalid_frames += 1
            return "crc_error"

        assert res.sn is not None and res.payload is not None
        sn = res.sn
        payload = res.payload

        if sn == SN_DEBUG:
            self.training_frames += 1
            return "ok"

        if sn == SN_HEADER:
            encoded_len, encoded_crc = struct.unpack(">II", payload[:8])
            if len(payload) >= 16:
                raw_len, raw_crc = struct.unpack(">II", payload[8:16])
                if raw_len > MAX_FILE_SIZE:
                    self.invalid_frames += 1
                    return "invalid"
            else:
                raw_len, raw_crc = None, None

            if encoded_len > MAX_FILE_SIZE or (
                encoded_len == 0 and (raw_len is None or raw_len != 0)
            ):
                self.invalid_frames += 1
                return "invalid"

            self._commit_header(encoded_len, encoded_crc, raw_len, raw_crc)
            return "ok"

        if not self.header_received:
            return "ok"  # Wait for a valid file header; never guess a length.

        if not (SN_DATA_START <= sn < SN_DATA_START + self.expected_frames):
            self.invalid_frames += 1
            return "invalid"

        if self.file_complete:
            return "ok"

        offset = (sn - SN_DATA_START) * self.payload_data_len
        chunk = payload[: min(self.payload_data_len, self.file_info_len - offset)]
        old = self._frames.get(sn)
        if old is not None:
            self.duplicates += 1
            if old == chunk:
                return "ok"
            # Never replace an already stored good frame with a differing copy unless
            # the new copy's per-frame CRC passed (guaranteed here) AND either the
            # stored copy was not marked CRC-OK or whole-file verification failed.
            if self._frame_crc_ok.get(sn, True) and self._state != "crc_failed":
                return "ok"
            self.encoded_received += len(chunk) - len(old)
        else:
            self.encoded_received += len(chunk)

        self._frames[sn] = chunk
        self._frame_crc_ok[sn] = True
        self.total_file_frame_num = len(self._frames)
        self.max_sequence = max(self.max_sequence, sn)
        self._last_data = time.monotonic()
        if len(self._frames) == self.expected_frames:
            self._finish()
        return "ok"

    def _find_candidate(self, offset: int) -> Optional[int]:
        """Find first preamble match index >= offset, or None."""
        if _np is not None:
            data = self._buffer[offset:]
            signs = data.astype(_np.int16) * 2 - 1
            scores = _np.correlate(signs, self._pattern, mode="valid")
            candidates = _np.flatnonzero(scores >= self._threshold)
            if not len(candidates):
                return None
            return offset + int(candidates[0])

        buf = self._buffer
        pre_len = self._pre_bits
        pat = self._pattern
        limit = len(buf) - pre_len + 1
        for pos in range(offset, limit):
            score = 0
            for k in range(pre_len):
                score += pat[k] if buf[pos + k] else -pat[k]
            if score >= self._threshold:
                return pos
        return None

    def feed_bits(self, bits: Sequence[int]) -> float:
        """Ingest 0/1 bits, process complete frames, keep partial tail buffered."""
        if _np is not None:
            incoming = _np.asarray(bits, dtype=_np.uint8) & 1
            if len(incoming):
                self._buffer = _np.concatenate((self._buffer, incoming))
        else:
            self._buffer.extend(int(b) & 1 for b in bits)

        offset = 0
        buf_len = len(self._buffer)
        while buf_len - offset >= self._frame_bits:
            start = self._find_candidate(offset)
            if start is None:
                offset = max(offset, buf_len - self._pre_bits + 1)
                break
            if buf_len - start < self._frame_bits:
                offset = start
                break
            status = self.handle_frame_bits(self._buffer[start : start + self._frame_bits])
            offset = start + (self._frame_bits if status == "ok" else 1)

        if offset:
            self._buffer = self._buffer[offset:]
        self.publish()
        return self.progress()

    def feed_bytes(self, data: bytes) -> float:
        """Ingest raw packed bytes (MSB-first bits) and process complete frames."""
        if _np is not None:
            bits = _np.unpackbits(_np.frombuffer(data, dtype=_np.uint8))
            return self.feed_bits(bits)
        return self.feed_bits(bytes_to_bits(data))

    def flush_truncated(self) -> int:
        """Inspect any trailing buffered bits at EOF for a truncated frame.

        Returns the number of newly detected truncated frames (0 or 1).
        """
        buf_len = len(self._buffer)
        if buf_len == 0:
            return 0
        if buf_len >= self._pre_bits:
            start = self._find_candidate(0)
            if start is not None and buf_len - start < self._frame_bits:
                self.truncated_frames += 1
                self.invalid_frames += 1
                self._buffer = self._buffer[0:0] if _np is not None else []
                return 1
        return 0
