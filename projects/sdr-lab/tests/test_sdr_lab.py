#!/usr/bin/env python3
"""Offline verification suite for portable sdr-node-ctl firmware & 4-board sdr-lab role manager."""
from __future__ import annotations

import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest


REPO_ROOT = Path(__file__).resolve().parents[3]
SDR_NODE_CTL = REPO_ROOT / 'projects' / 'fpga-platform' / 'target' / 'sdr-node-ctl'
BIT_TO_BITBIN = REPO_ROOT / 'projects' / 'fpga-platform' / 'scripts' / 'bit_to_bitbin.py'
SDR_LAB_DIR = REPO_ROOT / 'projects' / 'sdr-lab'
if str(SDR_LAB_DIR) not in sys.path:
    sys.path.insert(0, str(SDR_LAB_DIR))

import sdr_lab as lab  # noqa: E402


def _make_mock_sysroot(root: Path, board: str, profile: str = 'bypass') -> Path:
    """Create a realistic mock Linux sysfs/proc tree for PlutoSky or ZedBoard."""
    (root / 'proc' / 'device-tree').mkdir(parents=True)
    (root / 'lib' / 'firmware').mkdir(parents=True)
    (root / 'var' / 'run').mkdir(parents=True)
    (root / 'sys' / 'class' / 'fpga_manager' / 'fpga0').mkdir(parents=True)
    (root / 'sys' / 'bus' / 'spi' / 'drivers' / 'ad9361').mkdir(parents=True)
    (root / 'sys' / 'bus' / 'platform' / 'drivers' / 'cf_axi_adc').mkdir(parents=True)
    (root / 'sys' / 'bus' / 'platform' / 'drivers' / 'cf_axi_dds').mkdir(parents=True)
    (root / 'sys' / 'bus' / 'platform' / 'drivers' / 'dma-axi-dmac').mkdir(parents=True)

    if board == 'zedboard_fmcomms2':
        (root / 'proc' / 'device-tree' / 'model').write_bytes(b'Xilinx Zynq ZED\x00')
        sysid_dev = root / 'sys' / 'bus' / 'platform' / 'devices' / '45000000.axi-sysid-0'
        sysid_dev.mkdir(parents=True)
        (sysid_dev / 'sysid').write_text(f'[fmcomms2] on [zed] fpga-platform:{profile}\n', encoding='utf-8')
        spi_name = 'spi1.0'
        dma_names = ['7c400000.dma-controller', '7c420000.dma-controller']
    else:
        (root / 'proc' / 'device-tree' / 'model').write_bytes(b'PlutoSky Z7020 SDR\x00')
        spi_name = 'spi0.0'
        dma_names = ['7c400000.dma', '7c420000.dma']

    # Driver bindings + unbind/bind endpoints
    for drv, names in [
        (root / 'sys' / 'bus' / 'spi' / 'drivers' / 'ad9361', [spi_name]),
        (root / 'sys' / 'bus' / 'platform' / 'drivers' / 'cf_axi_adc', ['79020000.cf-ad9361-lpc']),
        (root / 'sys' / 'bus' / 'platform' / 'drivers' / 'cf_axi_dds', ['79024000.cf-ad9361-dds-core-lpc']),
        (root / 'sys' / 'bus' / 'platform' / 'drivers' / 'dma-axi-dmac', dma_names),
    ]:
        (drv / 'unbind').write_text('', encoding='utf-8')
        (drv / 'bind').write_text('', encoding='utf-8')
        for nm in names:
            (drv / nm).mkdir()

    # IIO sysfs devices
    for idx, name in enumerate(['ad9361-phy', 'cf-ad9361-lpc', 'cf-ad9361-dds-core-lpc']):
        d = root / 'sys' / 'bus' / 'iio' / 'devices' / f'iio:device{idx}'
        d.mkdir(parents=True)
        (d / 'name').write_text(name + '\n', encoding='utf-8')
        if name == 'ad9361-phy':
            (d / 'ensm_mode').write_text('fdd\n', encoding='utf-8')
            (d / 'out_altvoltage0_RX_LO_frequency').write_text('2450000000\n', encoding='utf-8')
            (d / 'out_altvoltage1_TX_LO_frequency').write_text('2450000000\n', encoding='utf-8')
            (d / 'in_voltage_sampling_frequency').write_text('20000000\n', encoding='utf-8')
            (d / 'out_voltage_sampling_frequency').write_text('20000000\n', encoding='utf-8')
            (d / 'in_voltage_rf_bandwidth').write_text('18000000\n', encoding='utf-8')
            (d / 'out_voltage_rf_bandwidth').write_text('18000000\n', encoding='utf-8')
            (d / 'in_voltage0_hardwaregain').write_text('35\n', encoding='utf-8')
            (d / 'in_voltage1_hardwaregain').write_text('35\n', encoding='utf-8')
            (d / 'in_voltage0_gain_control_mode').write_text('manual\n', encoding='utf-8')
            (d / 'in_voltage1_gain_control_mode').write_text('manual\n', encoding='utf-8')
            (d / 'out_voltage0_hardwaregain').write_text('-10\n', encoding='utf-8')
            (d / 'out_voltage1_hardwaregain').write_text('-10\n', encoding='utf-8')
            (d / 'in_temp0_input').write_text('42000\n', encoding='utf-8')

    fm = root / 'sys' / 'class' / 'fpga_manager' / 'fpga0'
    (fm / 'state').write_text('operating\n', encoding='utf-8')
    (fm / 'flags').write_text('0\n', encoding='utf-8')
    (fm / 'firmware').write_text('', encoding='utf-8')

    mmio = root / 'mock_mmio.txt'
    mmio.write_text('0x43C00000=0x00000000\n0x79024418=0x00000000\n0x79024458=0x00000000\n', encoding='utf-8')
    return mmio


def _build_synthetic_bit(path: Path, part: str) -> None:
    def tlv(tag: str, text: str) -> bytes:
        b = text.encode('ascii') + b'\x00'
        return tag.encode('ascii') + struct.pack('>H', len(b)) + b

    hdr = b'\x00\x09\x0f\xf0\x0f\xf0\x0f\xf0\x0f\xf0\x00\x00\x01'
    hdr += tlv('a', 'system_top;Version=2026.1') + tlv('b', part) + tlv('c', '2026/12/09') + tlv('d', '12:00:00')
    payload = b'\xff\xff\xff\xff\xaa\x99\x55\x66\x20\x00\x00\x00\x11\x22\x33\x44'
    path.write_bytes(hdr + payload)


class TestBitToBitBin(unittest.TestCase):
    def test_tlv_metadata_and_word_swap_for_both_packages(self):
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            bit = d / 'system_top.bit'
            out_bin = d / 'system_top.bit.bin'
            _build_synthetic_bit(bit, '7z020clg484')
            res = subprocess.run(
                [sys.executable, str(BIT_TO_BITBIN), str(bit), str(out_bin), '--profile', 'bypass'],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('part=7z020clg484', res.stdout)
            meta = json.loads((d / 'bitstream-meta.json').read_text(encoding='utf-8'))
            self.assertEqual(meta['part'], '7z020clg484')
            self.assertEqual(meta['board'], 'zedboard_fmcomms2')
            self.assertEqual(meta['profile'], 'bypass')
            raw = out_bin.read_bytes()
            # 0xAA995566 byte-swapped -> 66 55 99 aa
            self.assertEqual(raw[:4], b'\x66\x55\x99\xaa')
            self.assertEqual(raw[-4:], b'\x44\x33\x22\x11')


class TestSdrNodeCtlFirmware(unittest.TestCase):
    def _run_ctl(self, sysroot: Path, mmio: Path, args: list[str]) -> subprocess.CompletedProcess:
        return subprocess.run(
            ['/bin/sh', str(SDR_NODE_CTL), '--sysroot', str(sysroot), '--mock-mmio-file', str(mmio), *args],
            capture_output=True, text=True,
        )

    def test_zedboard_vs_plutosky_discovery_and_cross_flash_guard(self):
        with tempfile.TemporaryDirectory() as td:
            zed_root = Path(td) / 'zed'
            zed_mmio = _make_mock_sysroot(zed_root, 'zedboard_fmcomms2')
            st = json.loads(self._run_ctl(zed_root, zed_mmio, ['status', '--json']).stdout)
            self.assertEqual(st['board_family'], 'zedboard_fmcomms2')
            self.assertEqual(st['expected_part'], '7z020clg484')
            self.assertFalse(st['has_tx_pa'])
            self.assertEqual(st['rx_channels_cpack'], 2)

            # Reject PlutoSky (clg400) image on ZedBoard
            bad = self._run_ctl(zed_root, zed_mmio, [
                'load-fpga', 'fpga_plutosky_bypass.bit.bin', '--expected-board', 'plutosky_7020', '--part', '7z020clg400',
            ])
            self.assertEqual(bad.returncode, 2)
            self.assertIn('REFUSING CROSS-BOARD FLASH', bad.stderr)

            # Stage valid ZedBoard ofdm_trx_siso image and load (must use spi1.0 + .dma-controller!)
            fw = zed_root / 'lib' / 'firmware' / 'fpga_zedboard_fmcomms2_ofdm_trx_siso.bit.bin'
            fw.write_bytes(b'\x66\x55\x99\xaa')
            ok = self._run_ctl(zed_root, zed_mmio, [
                'load-fpga', str(fw), '--expected-board', 'zedboard_fmcomms2', '--part', '7z020clg484',
            ])
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertIn('spi1.0', (zed_root / 'sys' / 'bus' / 'spi' / 'drivers' / 'ad9361' / 'unbind').read_text())
            self.assertIn(
                '7c400000.dma-controller',
                (zed_root / 'sys' / 'bus' / 'platform' / 'drivers' / 'dma-axi-dmac' / 'bind').read_text(),
            )

            # Emulate v5.0 OFDM TX slot loaded in MMIO: raw-iio --require-2rx without bypass image must reject;
            # with bypass staged it auto-switches to 2RX!
            zed_mmio.write_text('0x43C00000=0x44464531\n0x43C00004=0x00050002\n', encoding='utf-8')
            need_2rx = self._run_ctl(zed_root, zed_mmio, ['mode', 'raw-iio', '--require-2rx'])
            self.assertEqual(need_2rx.returncode, 3)
            self.assertIn('NEED_2RX_FPGA_RELOAD', need_2rx.stderr)

            (zed_root / 'lib' / 'firmware' / 'fpga_zedboard_fmcomms2_bypass.bit.bin').write_bytes(b'\x66\x55\x99\xaa')
            auto_2rx = self._run_ctl(zed_root, zed_mmio, ['mode', 'raw-iio', '--require-2rx'])
            self.assertEqual(auto_2rx.returncode, 0, auto_2rx.stderr)
            self.assertIn('fpga_zedboard_fmcomms2_bypass.bit.bin', (zed_root / 'sys' / 'class' / 'fpga_manager' / 'fpga0' / 'firmware').read_text())

            # Test ZedBoard 50 MSPS ceiling enforcement when ofdm_trx_siso is active
            zed_mmio.write_text('0x43C00000=0x44464531\n0x43C00004=0x00050002\n', encoding='utf-8')
            (zed_root / 'var' / 'run' / 'sdr-node-profile').write_text('ofdm_trx_siso\n', encoding='utf-8')
            over_fs = self._run_ctl(zed_root, zed_mmio, ['rf', 'set', '--fs', '61440000'])
            self.assertNotEqual(over_fs.returncode, 0)
            self.assertIn('50000000', over_fs.stderr)

    def test_plutosky_standalone_tx_sets_dds_sel_and_rejects_clg484(self):
        with tempfile.TemporaryDirectory() as td:
            p_root = Path(td) / 'pluto'
            p_mmio = _make_mock_sysroot(p_root, 'plutosky_7020')
            p_mmio.write_text('0x43C00000=0x44464531\n0x43C00004=0x00050002\n0x79024418=0x0\n0x79024458=0x0\n', encoding='utf-8')

            bad = self._run_ctl(p_root, p_mmio, ['load-fpga', 'fpga_zedboard_fmcomms2_bypass.bit.bin', '--part', '7z020clg484'])
            self.assertEqual(bad.returncode, 2)
            self.assertIn('REFUSING CROSS', bad.stderr)

            ok = self._run_ctl(p_root, p_mmio, ['mode', 'ofdm-standalone-tx'])
            self.assertEqual(ok.returncode, 0, ok.stderr)
            mmio_txt = p_mmio.read_text(encoding='utf-8')
            self.assertIn('0x43C00050=0x00001901', mmio_txt)
            self.assertIn('0x79024418=0x00000002', mmio_txt)
            self.assertIn('0x79024458=0x00000002', mmio_txt)


class TestSdrLabRoleManager(unittest.TestCase):
    def test_cross_board_pa_atten_swap_and_4board_scene(self):
        nodes = lab.default_nodes()
        zed1, pluto1 = nodes['zed-1'], nodes['pluto-1']

        # PA calibration: PlutoSky (+13 dB PA) gets +13 dB more attenuation than ZedBoard for same link
        self.assertAlmostEqual(lab.effective_tx_atten_db(pluto1, 'qpsk-video'), 20.0)
        self.assertAlmostEqual(lab.effective_tx_atten_db(zed1, 'qpsk-video'), 7.0)

        # Swap Zed -> Pluto vs Pluto -> Zed
        tx_req, rx_req, _ = lab.build_link_launches('ofdm-lr-video', pluto1, zed1, {})
        self.assertEqual(tx_req.preferred_profile, 'ofdm_trx_siso')
        self.assertEqual(rx_req.preferred_profile, 'ofdm_rx_mimo')
        self.assertTrue(rx_req.require_2rx)

        # Conflict check: assigning same board twice fails cleanly
        with self.assertRaises(ValueError):
            lab.validate_scene_assignments(
                nodes,
                ['fm-rx:node=pluto-1,freq=95.6e6'],
                ['qpsk-video:tx=zed-1,rx=pluto-1,freq=2.45e9'],
            )

        # Valid 4-board simultaneous topology: zed-1 -> pluto-1 link + pluto-2 FM RX + zed-2 SA monitoring 2.45 GHz
        prep_plans, launches, warnings = lab.validate_scene_assignments(
            nodes,
            ['fm-rx:node=pluto-2,freq=95.6e6', 'sa:node=zed-2,freq=2.45e9,span=4e6'],
            ['qpsk-video:tx=zed-1,rx=pluto-1,freq=2.45e9,headless=1,duration=5'],
        )
        self.assertEqual(warnings, [])
        self.assertEqual(len(prep_plans), 4)
        self.assertEqual(len(launches), 4)

        # Two simultaneous TX boards on the same frequency trigger a clear warning
        _, _, col_warn = lab.validate_scene_assignments(
            nodes,
            ['vna-s11:node=zed-2,freq=2.45e9'],
            ['qpsk-video:tx=zed-1,rx=pluto-1,freq=2.45e9'],
        )
        self.assertTrue(any('TX frequency collision risk' in w for w in col_warn))

    def test_live_simulate_single_roles_via_cli(self):
        with tempfile.TemporaryDirectory() as td:
            out_json = Path(td) / 'sa.json'
            res_fm = subprocess.run(
                [sys.executable, str(SDR_LAB_DIR / 'sdr_lab.py'), 'run', 'fm-rx', '--node', 'zed-1', '--simulate', '--headless', '--duration', '0.6'],
                capture_output=True, text=True,
            )
            self.assertEqual(res_fm.returncode, 0, res_fm.stderr)

            res_sa = subprocess.run(
                [sys.executable, str(SDR_LAB_DIR / 'sdr_lab.py'), 'run', 'vna-s11', '--node', 'zed-2', '--simulate', '--headless', '--', '--json-out', str(out_json)],
                capture_output=True, text=True,
            )
            self.assertEqual(res_sa.returncode, 0, res_sa.stderr)
            self.assertTrue(out_json.is_file())


if __name__ == '__main__':
    unittest.main()
