#!/usr/bin/env python3
"""Read-only bench preflight and offline video scoring for the 920 MHz SISO demo.

No radio configuration, remote commands, credentials or RF transmission.
Network checks use the two supplied IPv4 addresses on a directly attached LAN.
"""
import argparse
import ipaddress
import json
import math
from pathlib import Path
import subprocess
import sys

import iio_burst_link as link


def check_boards(tx, rx, known_hosts):
    """Verify pinned identities and distinct neighbors without authenticating."""
    hosts = [str(ipaddress.IPv4Address(ip.removeprefix('ip:'))) for ip in (tx, rx)]
    if hosts[0] == hosts[1]:
        return ['TX and RX have the same IP address']
    issues = []
    keys = []
    for role, host in zip(('TX', 'RX'), hosts):
        pinned = subprocess.run(['ssh-keygen', '-F', host, '-f', str(known_hosts)],
                                capture_output=True, text=True, timeout=4)
        pins = {line.split()[2] for line in pinned.stdout.splitlines()
                if len(line.split()) >= 3 and line.split()[1] == 'ssh-ed25519'}
        scan = subprocess.run(['ssh-keyscan', '-T', '3', '-t', 'ed25519', host],
                              capture_output=True, text=True, timeout=6)
        observed = {line.split()[2] for line in scan.stdout.splitlines()
                    if len(line.split()) == 3 and line.split()[1] == 'ssh-ed25519'}
        if not observed:
            issues.append(f'{role} did not return a host key')
        elif not pins:
            issues.append(f'{role} has no pinned host key')
        elif not observed <= pins:
            issues.append(f'{role} host key changed. Verify on its physical console')
        keys.append(observed)
    if keys[0] & keys[1]:
        issues.append('TX and RX share an SSH identity')
    neighbors = {}
    for line in Path('/proc/net/arp').read_text().splitlines()[1:]:
        ip, _, flags, mac, _, device = line.split()
        if ip in hosts and int(flags, 16) & 2:
            neighbors[ip] = (device, mac.lower())
    if len(neighbors) != 2:
        issues.append('Cannot confirm two direct Ethernet neighbors')
    elif neighbors[hosts[0]] == neighbors[hosts[1]]:
        issues.append('Duplicate MAC address on the same Ethernet interface')
    return issues


def score(stats):
    """Score the ten-minute software rehearsal separately from hardware signoff."""
    failed = []
    if stats.get('simulated') is not True:
        raise ValueError('Expected a simulated run')
    for key, target in [('freq_hz', 920e6), ('codec', 'h265'), ('bitrate_kbps', 275),
                        ('mimo_mode', 'siso'), ('modulation', 'BPSK'), ('target_fps', 15),
                        ('width', 1280), ('height', 720), ('k_chunks', 6), ('m_parity', 3)]:
        if stats.get(key) != target:
            failed.append(f'Unexpected {key}')
    if stats['link_metrics']['sample_rate_hz'] != 2500000:
        failed.append('Unexpected sample rate')
    duration = stats['duration_s']
    if not math.isfinite(duration) or duration < 600:
        failed.append('Incomplete ten-minute run')
    if stats['rx_frames_decoded'] < 14 * duration or not stats['rx_frames_decoded']:
        failed.append('Average below 14 fps')
    if not 0 < stats['max_frame_gap_s'] < .5:
        failed.append('Frame gap outside (0, 500 ms)')
    fec = stats['fec']
    if (not stats['tx_complete_blocks'] or fec['blocks_ok'] < stats['tx_complete_blocks']
            or fec['blocks_dropped'] or fec['blocks_crc_err'] or stats['tx_send_errors']):
        failed.append('Block loss, CRC error or send failure')
    return failed


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument('--preflight', action='store_true', help='Check network identities only')
    mode.add_argument('--score', type=Path, help='Score a replay_video_channel.py JSON result')
    ap.add_argument('--tx-ip', default=link.DEFAULT_TX_IP)
    ap.add_argument('--rx-ip', default=link.DEFAULT_RX_IP)
    args = ap.parse_args()
    try:
        if args.preflight:
            issues = check_boards(args.tx_ip, args.rx_ip, link._project_known_hosts())
            label = 'Network preflight only. RF cable and pad require physical verification.'
        else:
            issues = score(json.loads(args.score.read_text()))
            label = 'Software rehearsal only. RF and glass-to-glass latency remain unverified.'
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError) as exc:
        ap.error(str(exc))
    print(json.dumps(dict(scope=label, passed=not issues, issues=issues), indent=2))
    return int(bool(issues))


if __name__ == '__main__':
    sys.exit(main())
