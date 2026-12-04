#!/usr/bin/env python3
"""Offline unit tests for projects/ofdm-link/scripts/lib/bench-env.sh."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[4]
BENCH_ENV_SH = REPO_ROOT / "projects" / "ofdm-link" / "scripts" / "lib" / "bench-env.sh"


def _run_bench_env(root_dir: Path, extra_env: dict | None = None) -> dict[str, str]:
    cmd = (
        f'source "{BENCH_ENV_SH}"; '
        f'ofdm_load_bench_env "{root_dir}"; '
        'printf "TX_URI=%s\\nRX_URI=%s\\nTX_IP=%s\\nRX_IP=%s\\nLOADED=%s\\nCUSTOM=%s\\n" '
        '"$TX_URI" "$RX_URI" "$TX_IP" "$RX_IP" "$OFDM_BENCH_ENV_LOADED" "${CUSTOM_VAR:-}"'
    )
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": os.environ.get("HOME", "/tmp"),
    }
    if extra_env:
        env.update(extra_env)
    proc = subprocess.run(
        ["bash", "-c", cmd],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    out = {}
    for line in proc.stdout.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
    return out


class TestBenchEnv(unittest.TestCase):
    def test_defaults_without_bench_env_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            res = _run_bench_env(Path(tmp))
            self.assertEqual(res["LOADED"], "0")
            self.assertEqual(res["TX_URI"], "ip:192.168.5.201")
            self.assertEqual(res["RX_URI"], "ip:192.168.5.200")
            self.assertEqual(res["TX_IP"], "192.168.5.201")
            self.assertEqual(res["RX_IP"], "192.168.5.200")

    def test_parses_quotes_comments_export_and_crlf(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bench.env").write_bytes(
                b"# leading comment\r\n"
                b"  export TX_URI = \"ip:192.168.5.211\"  \r\n"
                b"RX_URI='ip:192.168.5.210'\r\n"
                b"CUSTOM_VAR=hello world\r\n"
            )
            res = _run_bench_env(root)
            self.assertEqual(res["LOADED"], "1")
            self.assertEqual(res["TX_URI"], "ip:192.168.5.211")
            self.assertEqual(res["RX_URI"], "ip:192.168.5.210")
            self.assertEqual(res["TX_IP"], "192.168.5.211")
            self.assertEqual(res["RX_IP"], "192.168.5.210")
            self.assertEqual(res["CUSTOM"], "hello world")

    def test_explicit_env_overrides_bench_env(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bench.env").write_text(
                "TX_URI=ip:10.0.0.1\nRX_URI=ip:10.0.0.2\n", encoding="utf-8"
            )
            res = _run_bench_env(
                root,
                extra_env={
                    "TX_URI": "ip:192.168.5.221",
                    "RX_IP": "192.168.5.220",
                },
            )
            self.assertEqual(res["TX_URI"], "ip:192.168.5.221")
            self.assertEqual(res["TX_IP"], "192.168.5.221")
            # RX_URI came from bench.env, explicit RX_IP was preserved
            self.assertEqual(res["RX_URI"], "ip:10.0.0.2")
            self.assertEqual(res["RX_IP"], "192.168.5.220")

    def test_tx_ip_sets_tx_uri_when_uri_unset(self):
        with tempfile.TemporaryDirectory() as tmp:
            res = _run_bench_env(
                Path(tmp),
                extra_env={"TX_IP": "192.168.5.231", "RX_IP": "192.168.5.230"},
            )
            self.assertEqual(res["TX_URI"], "ip:192.168.5.231")
            self.assertEqual(res["RX_URI"], "ip:192.168.5.230")
            self.assertEqual(res["TX_IP"], "192.168.5.231")
            self.assertEqual(res["RX_IP"], "192.168.5.230")

    def test_non_ip_uri_leaves_ip_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            res = _run_bench_env(
                Path(tmp),
                extra_env={"TX_URI": "usb:1.2.3", "RX_URI": "local:"},
            )
            self.assertEqual(res["TX_URI"], "usb:1.2.3")
            self.assertEqual(res["RX_URI"], "local:")
            self.assertEqual(res["TX_IP"], "")
            self.assertEqual(res["RX_IP"], "")

    def test_no_shell_evaluation_of_values(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            marker = root / "pwned"
            (root / "bench.env").write_text(
                f"CUSTOM_VAR=$(touch {marker})\n", encoding="utf-8"
            )
            res = _run_bench_env(root)
            self.assertFalse(marker.exists())
            self.assertEqual(res["CUSTOM"], f"$(touch {marker})")


if __name__ == "__main__":
    unittest.main()
