#!/usr/bin/env python3
"""Offline tests for the legacy/app C99 IMG1 and VID1 tools.

Runnable directly (`python3 projects/ofdm-link/tests/cimg/test_cimg.py`)
or via pytest (`python3 -m pytest projects/ofdm-link/tests/cimg -q`).
"""

import hashlib
import os
import resource
import shutil
import signal
import socket
import struct
import subprocess
import tempfile
import time
import unittest
import zlib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[4]
APP_DIR = REPO_ROOT / "projects" / "ofdm-link" / "legacy" / "app"
IMGTX = APP_DIR / "imgtx"
IMGRX = APP_DIR / "imgrx"
VIDTX = APP_DIR / "vidtx"
VIDRX = APP_DIR / "vidrx"
VERIFY_VID = APP_DIR / "verify_vid_pattern.py"


def free_tcp_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def free_udp_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def start_rx(cmd, ready_substring: str, env=None, preexec_fn=None) -> subprocess.Popen:
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
        preexec_fn=preexec_fn,
    )
    deadline = time.monotonic() + 5.0
    assert proc.stdout is not None
    while time.monotonic() < deadline:
        line = proc.stdout.readline()
        if not line:
            break
        if ready_substring in line:
            return proc
    out_rem, err_rem = proc.communicate(timeout=2)
    raise AssertionError(
        f"Receiver {cmd} failed to become ready (rc={proc.returncode}): "
        f"stdout={out_rem!r} stderr={err_rem!r}"
    )


def build_img1_frame(name: bytes, size: int, sha256_digest: bytes, payload: bytes) -> bytes:
    return (
        b"IMG1"
        + struct.pack(">H", len(name))
        + name
        + struct.pack(">Q", size)
        + sha256_digest
        + payload
    )


def build_vid1_dgram(
    frame_id: int,
    frag_id: int,
    frag_count: int,
    payload: bytes,
    crc: int | None = None,
) -> bytes:
    if crc is None:
        crc = zlib.crc32(payload) & 0xFFFFFFFF
    return (
        b"VID1"
        + struct.pack(">IHHQHI", frame_id, frag_id, frag_count, 123456, len(payload), crc)
        + payload
    )


class TestCImgAndVid(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        subprocess.run(["make", "-C", str(APP_DIR), "clean"], check=True)
        res = subprocess.run(
            ["make", "-C", str(APP_DIR)],
            capture_output=True,
            text=True,
            check=True,
        )
        cls.build_output = res.stdout + res.stderr
        for binary in (IMGTX, IMGRX, VIDTX, VIDRX):
            if not binary.is_file():
                raise AssertionError(f"Expected built binary missing: {binary}")

    def test_01_cli_argument_validation(self) -> None:
        for bad_port in ("0", "65536", "-1", "abc", "5000abc", ""):
            r1 = subprocess.run([str(IMGRX), "--port", bad_port], capture_output=True, text=True)
            self.assertEqual(r1.returncode, 2, f"imgrx accepted bad port {bad_port!r}")
            r2 = subprocess.run(
                [str(IMGTX), "127.0.0.1", "--port", bad_port, "foo"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r2.returncode, 2, f"imgtx accepted bad port {bad_port!r}")

        r_win = subprocess.run([str(VIDRX), "--window", "1024"], capture_output=True, text=True)
        self.assertEqual(r_win.returncode, 2, "vidrx should reject unbounded --window 1024")

    def test_02_img1_roundtrip_multi_file_and_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            src_dir = tmp_path / "src"
            rx_dir = tmp_path / "rx"
            src_dir.mkdir()

            empty_file = src_dir / "empty.bin"
            empty_file.write_bytes(b"")
            big_file = src_dir / "payload.bin"
            big_data = os.urandom(180 * 1024 + 17)
            big_file.write_bytes(big_data)

            port = free_tcp_port()
            rx = start_rx(
                [str(IMGRX), "--port", str(port), "--outdir", str(rx_dir), "--once"],
                "imgrx listening",
            )
            tx = subprocess.run(
                [str(IMGTX), "127.0.0.1", "--port", str(port), str(empty_file), str(big_file)],
                capture_output=True,
                text=True,
                timeout=10,
            )
            rx_out, rx_err = rx.communicate(timeout=10)
            self.assertEqual(tx.returncode, 0, f"imgtx failed: {tx.stderr}")
            self.assertEqual(rx.returncode, 0, f"imgrx failed: {rx_err}")
            self.assertIn("sha256 OK", rx_out)
            self.assertEqual((rx_dir / "empty.bin").read_bytes(), b"")
            self.assertEqual((rx_dir / "payload.bin").read_bytes(), big_data)
            self.assertEqual(sorted(p.name for p in rx_dir.iterdir()), ["empty.bin", "payload.bin"])

    def test_03_corrupted_payload_rejected_and_no_output_left(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rx_dir = Path(tmp) / "rx"
            port = free_tcp_port()
            rx = start_rx(
                [str(IMGRX), "--port", str(port), "--outdir", str(rx_dir), "--once"],
                "imgrx listening",
            )
            good_payload = b"hello world" * 100
            bad_payload = b"X" + good_payload[1:]
            want_hash = hashlib.sha256(good_payload).digest()
            pkt = build_img1_frame(b"corrupt.bin", len(bad_payload), want_hash, bad_payload)
            with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
                s.sendall(pkt)
            rx_out, rx_err = rx.communicate(timeout=10)
            self.assertNotEqual(rx.returncode, 0)
            self.assertIn("sha256 MISMATCH!", rx_out)
            self.assertEqual(list(rx_dir.iterdir()), [], f"leftover files: {rx_err}")

    def test_04_truncated_and_unsafe_names_leave_no_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rx_dir = Path(tmp) / "rx"
            port = free_tcp_port()
            rx = start_rx(
                [str(IMGRX), "--port", str(port), "--outdir", str(rx_dir), "--once"],
                "imgrx listening",
            )
            payload = b"partial-data"
            pkt = build_img1_frame(b"trunc.bin", 1024, hashlib.sha256(payload).digest(), payload)
            with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
                s.sendall(pkt)
            _, _ = rx.communicate(timeout=10)
            self.assertNotEqual(rx.returncode, 0)
            self.assertEqual(list(rx_dir.iterdir()), [])

            port2 = free_tcp_port()
            rx2 = start_rx(
                [str(IMGRX), "--port", str(port2), "--outdir", str(rx_dir), "--once"],
                "imgrx listening",
            )
            pkt2 = build_img1_frame(b"..", 0, hashlib.sha256(b"").digest(), b"")
            with socket.create_connection(("127.0.0.1", port2), timeout=5) as s:
                s.sendall(pkt2)
            _, rx2_err = rx2.communicate(timeout=10)
            self.assertNotEqual(rx2.returncode, 0)
            self.assertIn("unsafe filename", rx2_err)
            self.assertEqual(list(rx_dir.iterdir()), [])

    def test_05_existing_output_not_overwritten(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            src_dir = tmp_path / "src"
            rx_dir = tmp_path / "rx"
            src_dir.mkdir()
            rx_dir.mkdir()

            existing = rx_dir / "keep.bin"
            existing.write_bytes(b"ORIGINAL_CONTENT")

            symlink_target = tmp_path / "should_not_create.txt"
            dangling = rx_dir / "dangling.bin"
            dangling.symlink_to(symlink_target)

            new_file = src_dir / "keep.bin"
            new_file.write_bytes(b"NEW_OVERWRITE_ATTEMPT")
            new_sym = src_dir / "dangling.bin"
            new_sym.write_bytes(b"SYMLINK_OVERWRITE_ATTEMPT")

            for fpath in (new_file, new_sym):
                port = free_tcp_port()
                rx = start_rx(
                    [str(IMGRX), "--port", str(port), "--outdir", str(rx_dir), "--once"],
                    "imgrx listening",
                )
                subprocess.run(
                    [str(IMGTX), "127.0.0.1", "--port", str(port), str(fpath)],
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                _, rx_err = rx.communicate(timeout=10)
                self.assertNotEqual(rx.returncode, 0)
                self.assertIn("refusing to overwrite", rx_err)

            self.assertEqual(existing.read_bytes(), b"ORIGINAL_CONTENT")
            self.assertTrue(dangling.is_symlink())
            self.assertFalse(symlink_target.exists())
            self.assertEqual(sorted(p.name for p in rx_dir.iterdir()), ["dangling.bin", "keep.bin"])

    def test_06_write_failure_dev_full_style_detected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            src_dir = tmp_path / "src"
            rx_dir = tmp_path / "rx"
            src_dir.mkdir()
            rx_dir.mkdir()

            # Build a tiny LD_PRELOAD shim that fails fwrite/fflush on imgrx temp files
            # with ENOSPC, matching /dev/full semantics on both buffered and unbuffered paths.
            shim_c = tmp_path / "enospc_shim.c"
            shim_so = tmp_path / "enospc_shim.so"
            shim_c.write_text(
                "#define _GNU_SOURCE\n"
                "#include <dlfcn.h>\n"
                "#include <errno.h>\n"
                "#include <stdio.h>\n"
                "#include <string.h>\n"
                "#include <unistd.h>\n"
                "static int is_imgrx_tmp(FILE *stream) {\n"
                "    if (!stream) return 0;\n"
                "    int fd = fileno(stream);\n"
                "    if (fd < 0) return 0;\n"
                "    char procpath[64], target[512];\n"
                "    snprintf(procpath, sizeof(procpath), \"/proc/self/fd/%d\", fd);\n"
                "    ssize_t rlen = readlink(procpath, target, sizeof(target) - 1);\n"
                "    if (rlen <= 0) return 0;\n"
                "    target[rlen] = '\\0';\n"
                "    return strstr(target, \".imgrx.\") != NULL;\n"
                "}\n"
                "size_t fwrite(const void *ptr, size_t size, size_t nmemb, FILE *stream) {\n"
                "    static size_t (*real_fwrite)(const void *, size_t, size_t, FILE *) = NULL;\n"
                "    if (!real_fwrite) real_fwrite = dlsym(RTLD_NEXT, \"fwrite\");\n"
                "    if (is_imgrx_tmp(stream) && size * nmemb >= 4096) {\n"
                "        errno = ENOSPC;\n"
                "        return 0;\n"
                "    }\n"
                "    return real_fwrite(ptr, size, nmemb, stream);\n"
                "}\n"
                "int fflush(FILE *stream) {\n"
                "    static int (*real_fflush)(FILE *) = NULL;\n"
                "    if (!real_fflush) real_fflush = dlsym(RTLD_NEXT, \"fflush\");\n"
                "    if (is_imgrx_tmp(stream)) {\n"
                "        errno = ENOSPC;\n"
                "        return EOF;\n"
                "    }\n"
                "    return real_fflush(stream);\n"
                "}\n"
            )
            subprocess.run(
                ["cc", "-shared", "-fPIC", "-O2", "-o", str(shim_so), str(shim_c), "-ldl"],
                check=True,
            )

            # Small file exercises fflush/fclose ENOSPC detection; large file exercises fwrite ENOSPC.
            small_f = src_dir / "small.bin"
            small_f.write_bytes(b"small-enospc-test")
            large_f = src_dir / "large.bin"
            large_f.write_bytes(b"L" * (128 * 1024))

            env = os.environ.copy()
            env["LD_PRELOAD"] = str(shim_so)

            for fpath in (small_f, large_f):
                port = free_tcp_port()
                rx = start_rx(
                    [str(IMGRX), "--port", str(port), "--outdir", str(rx_dir), "--once"],
                    "imgrx listening",
                    env=env,
                )
                subprocess.run(
                    [str(IMGTX), "127.0.0.1", "--port", str(port), str(fpath)],
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                _, rx_err = rx.communicate(timeout=10)
                self.assertNotEqual(rx.returncode, 0)
                self.assertIn("write error", rx_err)
                self.assertEqual(list(rx_dir.iterdir()), [])

            # Also verify RLIMIT_FSIZE write failure without LD_PRELOAD.
            def limit_fsize() -> None:
                signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
                resource.setrlimit(resource.RLIMIT_FSIZE, (4096, 4096))

            port = free_tcp_port()
            rx = start_rx(
                [str(IMGRX), "--port", str(port), "--outdir", str(rx_dir), "--once"],
                "imgrx listening",
                preexec_fn=limit_fsize,
            )
            subprocess.run(
                [str(IMGTX), "127.0.0.1", "--port", str(port), str(large_f)],
                capture_output=True,
                text=True,
                timeout=10,
            )
            _, rx_err = rx.communicate(timeout=10)
            self.assertNotEqual(rx.returncode, 0)
            self.assertIn("write error", rx_err)
            self.assertEqual(list(rx_dir.iterdir()), [])

    def test_07_imgtx_sigpipe_tolerant_and_file_change_aborts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            src_file = tmp_path / "sigpipe.bin"
            src_file.write_bytes(os.urandom(512 * 1024))

            srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            srv.bind(("127.0.0.1", 0))
            srv.listen(1)
            port = srv.getsockname()[1]

            tx = subprocess.Popen(
                [str(IMGTX), "127.0.0.1", "--port", str(port), str(src_file)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            conn, _ = srv.accept()
            conn.recv(16)
            conn.close()
            srv.close()

            _, tx_err = tx.communicate(timeout=10)
            # Must exit cleanly with code 1, NOT crash via SIGPIPE (-13).
            self.assertEqual(tx.returncode, 1, f"unexpected rc={tx.returncode} stderr={tx_err}")

            # Verify imgtx detects an input file changing between pass 1 and pass 2.
            shim_c = tmp_path / "mutate_shim.c"
            shim_so = tmp_path / "mutate_shim.so"
            shim_c.write_text(
                "#define _GNU_SOURCE\n"
                "#include <dlfcn.h>\n"
                "#include <stdio.h>\n"
                "#include <string.h>\n"
                "FILE *fopen(const char *path, const char *mode) {\n"
                "    static FILE *(*real_fopen)(const char *, const char *) = NULL;\n"
                "    static int opens = 0;\n"
                "    if (!real_fopen) real_fopen = dlsym(RTLD_NEXT, \"fopen\");\n"
                "    if (path && strstr(path, \"changing.bin\") != NULL) {\n"
                "        opens++;\n"
                "        if (opens == 2) {\n"
                "            FILE *m = real_fopen(path, \"r+b\");\n"
                "            if (m) { fputc('Z', m); fclose(m); }\n"
                "        }\n"
                "    }\n"
                "    return real_fopen(path, mode);\n"
                "}\n"
            )
            subprocess.run(
                ["cc", "-shared", "-fPIC", "-O2", "-o", str(shim_so), str(shim_c), "-ldl"],
                check=True,
            )

            changing = tmp_path / "changing.bin"
            changing.write_bytes(b"A" * 4096)
            rx_dir = tmp_path / "rx"
            port2 = free_tcp_port()
            rx = start_rx(
                [str(IMGRX), "--port", str(port2), "--outdir", str(rx_dir), "--once"],
                "imgrx listening",
            )
            env = os.environ.copy()
            env["LD_PRELOAD"] = str(shim_so)
            tx2 = subprocess.run(
                [str(IMGTX), "127.0.0.1", "--port", str(port2), str(changing)],
                capture_output=True,
                text=True,
                env=env,
                timeout=10,
            )
            rx2_out, rx2_err = rx.communicate(timeout=10)
            self.assertEqual(tx2.returncode, 1, f"imgtx should abort on pass-2 change: {tx2.stderr}")
            self.assertIn("changed between passes", tx2.stderr)
            self.assertEqual(rx.returncode, 0, f"expected clean 0-file close when tx aborts pre-header: {rx2_err}")
            self.assertEqual(list(rx_dir.iterdir()), [], f"rx leftover: {rx2_out} {rx2_err}")

            # Also verify mid-stream content change (after header is sent) aborts both sides.
            shim2_c = tmp_path / "mutate_mid_shim.c"
            shim2_so = tmp_path / "mutate_mid_shim.so"
            shim2_c.write_text(
                "#define _GNU_SOURCE\n"
                "#include <dlfcn.h>\n"
                "#include <stdio.h>\n"
                "#include <string.h>\n"
                "static FILE *pass2_fp = NULL;\n"
                "static int reads = 0;\n"
                "FILE *fopen(const char *path, const char *mode) {\n"
                "    static FILE *(*real_fopen)(const char *, const char *) = NULL;\n"
                "    static int opens = 0;\n"
                "    if (!real_fopen) real_fopen = dlsym(RTLD_NEXT, \"fopen\");\n"
                "    FILE *fp = real_fopen(path, mode);\n"
                "    if (path && strstr(path, \"changing_mid.bin\") != NULL && strcmp(mode, \"rb\") == 0) {\n"
                "        opens++;\n"
                "        if (opens == 2) pass2_fp = fp;\n"
                "    }\n"
                "    return fp;\n"
                "}\n"
                "size_t fread(void *ptr, size_t size, size_t nmemb, FILE *stream) {\n"
                "    static size_t (*real_fread)(void *, size_t, size_t, FILE *) = NULL;\n"
                "    if (!real_fread) real_fread = dlsym(RTLD_NEXT, \"fread\");\n"
                "    size_t r = real_fread(ptr, size, nmemb, stream);\n"
                "    if (stream && stream == pass2_fp && r > 0) {\n"
                "        reads++;\n"
                "        if (reads == 1) ((unsigned char *)ptr)[0] ^= 0xff;\n"
                "    }\n"
                "    return r;\n"
                "}\n"
            )
            subprocess.run(
                ["cc", "-shared", "-fPIC", "-O2", "-o", str(shim2_so), str(shim2_c), "-ldl"],
                check=True,
            )
            changing_mid = tmp_path / "changing_mid.bin"
            changing_mid.write_bytes(b"B" * (128 * 1024))
            port3 = free_tcp_port()
            rx3 = start_rx(
                [str(IMGRX), "--port", str(port3), "--outdir", str(rx_dir), "--once"],
                "imgrx listening",
            )
            env2 = os.environ.copy()
            env2["LD_PRELOAD"] = str(shim2_so)
            tx3 = subprocess.run(
                [str(IMGTX), "127.0.0.1", "--port", str(port3), str(changing_mid)],
                capture_output=True,
                text=True,
                env=env2,
                timeout=10,
            )
            rx3_out, rx3_err = rx3.communicate(timeout=10)
            self.assertEqual(tx3.returncode, 1, f"imgtx should abort on pass-2 hash mismatch: {tx3.stderr}")
            self.assertIn("hash changed between passes", tx3.stderr)
            self.assertNotEqual(rx3.returncode, 0, f"imgrx should reject mismatched payload: {rx3_out} {rx3_err}")
            self.assertEqual(list(rx_dir.iterdir()), [], f"rx3 leftover: {rx3_out} {rx3_err}")

    def test_08_vid1_roundtrip_and_unexpected_sender_and_caps(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rx_dir = Path(tmp) / "vrx"
            port = free_udp_port()
            rx = start_rx(
                [str(VIDRX), "--port", str(port), "--outdir", str(rx_dir), "--duration", "5"],
                "vidrx listening",
            )

            # Send a rogue EOF before vidtx starts; vidrx must ignore it.
            rogue = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            rogue_eof = build_vid1_dgram(0, 0, 0, b"")
            rogue.sendto(rogue_eof, ("127.0.0.1", port))
            time.sleep(0.1)
            self.assertIsNone(rx.poll(), "vidrx exited on unattached rogue EOF")

            tx = subprocess.run(
                [
                    str(VIDTX),
                    "127.0.0.1",
                    "--port",
                    str(port),
                    "--fps",
                    "30",
                    "--width",
                    "320",
                    "--height",
                    "240",
                    "--frames",
                    "5",
                    "--seed",
                    "42",
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(tx.returncode, 0, f"vidtx failed: {tx.stderr}")
            # Also send a rogue datagram after stream starts (port may already have closed on real EOF).
            rogue.sendto(build_vid1_dgram(1, 0, 1, b"spoof"), ("127.0.0.1", port))
            rogue.close()

            rx_out, rx_err = rx.communicate(timeout=10)
            self.assertEqual(rx.returncode, 0, f"vidrx failed: {rx_err}")
            self.assertIn("complete=5", rx_out)
            self.assertIn("unexpected_sender=", rx_out)

            frame0 = rx_dir / "frame_00000000.rgb24"
            self.assertTrue(frame0.is_file())
            chk = subprocess.run(
                [
                    "python3",
                    str(VERIFY_VID),
                    str(frame0),
                    "--width",
                    "320",
                    "--height",
                    "240",
                    "--frame-id",
                    "0",
                    "--seed",
                    "42",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(chk.returncode, 0, chk.stdout + chk.stderr)

            # Verify mid-stream rogue EOF and oversized frag_count are ignored/dropped cleanly.
            rx_dir2 = Path(tmp) / "vrx2"
            port2 = free_udp_port()
            rx2 = start_rx(
                [str(VIDRX), "--port", str(port2), "--outdir", str(rx_dir2), "--duration", "2"],
                "vidrx listening",
            )
            legit = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            attacker = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            # Legit sender starts frame 0 (incomplete: 1 of 2 fragments).
            legit.sendto(build_vid1_dgram(0, 0, 2, b"part0"), ("127.0.0.1", port2))
            # Attacker sends rogue EOF and rogue fragment.
            attacker.sendto(build_vid1_dgram(0, 0, 0, b""), ("127.0.0.1", port2))
            attacker.sendto(build_vid1_dgram(0, 1, 2, b"spoof"), ("127.0.0.1", port2))
            time.sleep(0.1)
            self.assertIsNone(rx2.poll(), "vidrx exited on mid-stream rogue EOF")
            # Legit sender sends oversized frag_count (exceeds MAX_FRAGS_PER_FRAME=16384), then completes frame 0 and sends EOF.
            legit.sendto(build_vid1_dgram(1, 0, 20000, b"huge"), ("127.0.0.1", port2))
            legit.sendto(build_vid1_dgram(0, 1, 2, b"part1"), ("127.0.0.1", port2))
            legit.sendto(build_vid1_dgram(1, 0, 0, b""), ("127.0.0.1", port2))
            legit.close()
            attacker.close()

            rx2_out, rx2_err = rx2.communicate(timeout=10)
            self.assertEqual(rx2.returncode, 0, f"vidrx2 failed: {rx2_err}")
            self.assertIn("unexpected_sender=2", rx2_out)
            self.assertIn("malformed=1", rx2_out)
            self.assertIn("complete=1", rx2_out)
            self.assertEqual((rx_dir2 / "frame_00000000.rgb24").read_bytes(), b"part0part1")

    def test_09_vidrx_frame_and_total_memory_caps(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rx_dir = Path(tmp) / "vrx_cap"
            port = free_udp_port()
            rx = start_rx(
                [str(VIDRX), "--port", str(port), "--outdir", str(rx_dir), "--duration", "2", "--window", "8"],
                "vidrx listening",
            )
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            chunk = b"X" * 64000
            crc = zlib.crc32(chunk) & 0xFFFFFFFF
            # Exceed MAX_FRAME_BYTES (16 MiB) within frame 0: 257 * 64000 = 16,448,000,
            # and 263 * 64000 = 16,832,000 > 16 MiB (16,777,216). Pace slightly so we
            # do not overflow the 4 MiB kernel SO_RCVBUF during the loopback burst.
            for frag_id in range(264):
                sock.sendto(build_vid1_dgram(0, frag_id, 270, chunk, crc), ("127.0.0.1", port))
                if frag_id % 8 == 7:
                    time.sleep(0.001)
            # Fill 4 more incomplete frames (~16 MiB each) to hit MAX_TOTAL_BYTES (64 MiB).
            for fid in range(1, 5):
                for frag_id in range(256):
                    sock.sendto(build_vid1_dgram(fid, frag_id, 260, chunk, crc), ("127.0.0.1", port))
                    if frag_id % 8 == 7:
                        time.sleep(0.001)
            time.sleep(0.02)
            sock.sendto(build_vid1_dgram(5, 0, 0, b""), ("127.0.0.1", port))
            sock.close()

            rx_out, rx_err = rx.communicate(timeout=10)
            self.assertEqual(rx.returncode, 0, f"vidrx failed under cap pressure: {rx_err}")
            self.assertIn("safety limit", rx_err, f"rx_out={rx_out!r} rx_err={rx_err!r}")
            self.assertNotIn("out of memory", rx_err)
            # At least the over-cap fragments must be counted as malformed drops.
            self.assertNotIn("malformed=0", rx_out)
            self.assertEqual(list(rx_dir.iterdir()), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
