#!/usr/bin/env python3
"""Long-range UAV video link budget and modulation comparison for PlutoSky 7020.

Anchors the model to the measured >=1 km narrowband OFDM results and the
2026-12-14 conducted SISO bench sweep (30 dB pad + TX attenuation, 2.495 GHz,
RX gain 55 dB, Polar CFR ON, H.265 720p video, 1x2 MRC results from the 1 km
OTA report).  Run from anywhere:

    python3 long_range_link_budget.py            # tables
    python3 long_range_link_budget.py --plot DIR # also write PNG charts
"""
from __future__ import annotations

import argparse
import csv
import math
from pathlib import Path

import numpy as np

SPEED_OF_LIGHT = 299_792_458.0

# --- measured SISO bench sweep (2.495 GHz, 30 dB pad + TX atten, RX gain 55 dB)
# equivalent path loss = 30 dB pad + tx_atten (0 dBi reference, PA output fixed)
# values: (equiv_loss_db, fcs_ok, fcs_bad, frames_decoded, fec_recovered, blocks_dropped)
BENCH = {
    '5 MSPS QPSK 1/2 (3.0 Mbps)': [
        (70, 808, 0, 96, 0, 0), (80, 791, 0, 93, 0, 0), (90, 810, 0, 96, 0, 0),
        (94, 810, 0, 96, 0, 0), (96, 809, 1, 97, 1, 0), (98, 682, 130, 61, 50, 6),
        (100, 34, 752, 0, 0, 22),
    ],
    '2.5 MSPS QPSK 1/2 (1.5 Mbps)': [
        (80, 601, 0, 95, 0, 0), (90, 589, 0, 91, 0, 0), (100, 600, 3, 95, 3, 0),
        (102, 370, 242, 0, 30, 34), (103, 92, 519, 0, 0, 47), (105, 0, 609, 0, 0, 0),
    ],
    '2.5 MSPS BPSK 1/2 (0.75 Mbps)': [
        (90, 536, 0, 82, 0, 0), (100, 538, 0, 84, 0, 0), (102, 533, 4, 82, 3, 0),
        (103, 500, 37, 82, 21, 0), (105, 158, 360, 0, 1, 45), (110, 0, 111, 0, 0, 0),
    ],
}

# measured reliable video thresholds (equiv. path loss, 0 dBi, SISO, FEC video OK)
MEASURED = {
    '5 MSPS QPSK 1/2 (3.0 Mbps)': {
        'bw_mhz': 5.0, 'data_mbps': 3.0, 'loss_reliable_db': 96.0, 'loss_edge_db': 98.0,
        'sens_dbm': -80.8, 'ref_sens_dbm': -85.0, 'cp_us': 3.2,
    },
    '2.5 MSPS QPSK 1/2 (1.5 Mbps)': {
        'bw_mhz': 2.5, 'data_mbps': 1.5, 'loss_reliable_db': 100.0, 'loss_edge_db': 101.0,
        'sens_dbm': -84.2, 'ref_sens_dbm': -88.0, 'cp_us': 6.4,
    },
    '2.5 MSPS BPSK 1/2 (0.75 Mbps)': {
        'bw_mhz': 2.5, 'data_mbps': 0.75, 'loss_reliable_db': 103.0, 'loss_edge_db': 103.5,
        'sens_dbm': -87.2, 'ref_sens_dbm': -91.0, 'cp_us': 6.4,
    },
}

# nominal TX PA output at 0 dB TX attenuation (host nominal cal; PGA-102+ 15..20 dBm)
P_TX_DBM = 15.8
MRC_GAIN_DB = 2.5          # 1x2 MRC measured +2.2 (OTA) .. +3.0 (loopback)
NF_DB = 5.0

# Field-planning sensitivity grid (requested 6/10/15/20 dB margin, 0/8/14 dBi
# antenna gain per end, 0..3 dB total TX+RX cable/connector loss).
FADE_MARGINS_DB = (6.0, 10.0, 15.0, 20.0)
ANTENNA_GAINS_DBI = (0.0, 8.0, 14.0)
CABLE_LOSS_DB = (0.0, 1.0, 2.0, 3.0)


def fspl_db(freq_mhz: float, dist_km: float) -> float:
    return 32.44 + 20.0 * math.log10(freq_mhz) + 20.0 * math.log10(max(dist_km, 1e-9))


def range_km(freq_mhz: float, loss_budget_db: float) -> float:
    return 10.0 ** ((loss_budget_db - 32.44 - 20.0 * math.log10(freq_mhz)) / 20.0)


def max_range_table(freq_mhz=2450.0, mrc_db=MRC_GAIN_DB):
    rows = []
    for name, m in MEASURED.items():
        for ant in (0.0, 6.0, 14.0):
            for margin in (0.0, 10.0, 20.0):
                budget = m['loss_reliable_db'] + mrc_db + 2.0 * ant - margin
                rows.append({
                    'mode': name, 'ant_dbi': ant, 'margin_db': margin,
                    'budget_db': round(budget, 1), 'range_km': round(range_km(freq_mhz, budget), 2),
                })
    return rows


# analytical estimates for alternative modulations (not bench-measured), same
# receiver NF/implementation assumptions; sens_dbm at the RX antenna
def sensitivity_dbm(rb_bps: float, ebno_db: float, impl_db: float = 2.0) -> float:
    return -174.0 + NF_DB + 10.0 * math.log10(rb_bps) + ebno_db + impl_db


CANDIDATES = [
    # (name, occupied BW MHz, data Mbps, total_ebno_plus_impl_db or explicit sens dBm, hw, note)
    ('OFDM BPSK 1/2 @2.5 MSPS (measured)', 2.5, 0.75, None, 'existing RTL (ofdm_trx_siso/ofdm_rx_mimo)',
     'bench SISO reliable 103 dB equiv; +2.5 dB 1x2 MRC; CP 6.4 us'),
    ('OFDM QPSK 1/2 @2.5 MSPS (measured)', 2.5, 1.5, None, 'existing RTL',
     'bench SISO reliable 100 dB equiv; CP 6.4 us'),
    ('OFDM QPSK 1/2 @5 MSPS (measured)', 5.0, 3.0, None, 'existing RTL',
     'bench SISO reliable 96 dB equiv; CP 3.2 us'),
    ('Single-carrier QPSK 200 ksym/s R=1/2 (est.)', 0.27, 0.20, 5.0 + 2.5, 'new RTL (modem + equalizer)',
     'narrower BW ~21 dB better than 2.5 MHz OFDM; needs multipath equalizer'),
    ('GFSK/2-FSK 100 kbps +-50 kHz (est.)', 0.20, 0.10, 13.4 + 1.0 + 2.0, 'new RTL (FSK modem)',
     'noncoherent constant envelope, PA +2..3 dB; low-rate video/telemetry'),
    ('GFSK 50 kbps coded R=1/2 (est.)', 0.10, 0.05, 8.5 + 1.0 + 2.0, 'new RTL',
     'coded (100 kbps coded -> 50 kbps data); telemetry'),
    ('CSS/LoRa-like SF7 5.5 kbps 125 kHz (est.)', 0.125, 0.0055, -123.0, 'new RTL (CSS modem)',
     'SX1262-class ~-123 dBm; sub-GHz; telemetry only'),
    ('CSS/LoRa-like SF9 0.98 kbps 125 kHz (est.)', 0.125, 0.00098, -129.0, 'new RTL',
     'SX1262-class ~-129 dBm; extreme-range telemetry'),
    ('802.11b DSSS 1 Mbps (est.)', 22.0, 1.0, -95.0, 'new RTL',
     '~-95 dBm reference sensitivity; 22 MHz BW'),
    ('Analog NBFM composite video (est.)', 6.0, 0.0, -89.2, 'existing waveform-lab software',
     'FM threshold ~10 dB CNR in 6 MHz; no FEC/encryption'),
]


def candidate_table():
    rows = []
    for name, bw_mhz, rate_mbps, param, hw, note in CANDIDATES:
        if 'measured' in name:
            m = None
            for mv in MEASURED.values():
                if abs(mv['bw_mhz'] - bw_mhz) < 1e-6 and abs(mv['data_mbps'] - rate_mbps) < 1e-6:
                    m = mv
                    break
            sens = m['sens_dbm'] if m else None
            loss = m['loss_reliable_db'] if m else None   # SISO threshold
        elif param is not None and param < -50.0:
            # explicit sensitivity in dBm (CSS, 802.11b, NBFM rows)
            sens = float(param)
            loss = P_TX_DBM - sens
        else:
            sens = -174.0 + NF_DB + 10.0 * math.log10(rate_mbps * 1e6) + float(param)
            loss = P_TX_DBM - sens
        rows.append({
            'name': name, 'bw_mhz': bw_mhz, 'rate_mbps': rate_mbps,
            'sens_dbm': None if sens is None else round(sens, 1),
            'equiv_loss_siso_db': None if loss is None else round(loss, 1),
            'hw': hw, 'note': note,
        })
    return rows


def range_at(freq_mhz, loss_db, ant_dbi=6.0, margin_db=10.0):
    return range_km(freq_mhz, loss_db + 2.0 * ant_dbi - margin_db)


def sensitivity_table(freq_mhz=2450.0, mrc_db=MRC_GAIN_DB):
    """Full range grid: mode x fade margin x antenna gain x total cable loss."""
    rows = []
    for name, m in MEASURED.items():
        for margin in FADE_MARGINS_DB:
            for ant in ANTENNA_GAINS_DBI:
                for loss in CABLE_LOSS_DB:
                    budget = m['loss_reliable_db'] + mrc_db + 2.0 * ant - margin - loss
                    rows.append({
                        'mode': name,
                        'freq_mhz': freq_mhz,
                        'antenna_per_end_dbi': ant,
                        'fade_margin_db': margin,
                        'cable_loss_total_db': loss,
                        'budget_db': round(budget, 1),
                        'range_km': round(range_km(freq_mhz, budget), 2),
                    })
    return rows


def write_sensitivity_csv(path: Path, freq_mhz=2450.0):
    rows = sensitivity_table(freq_mhz=freq_mhz)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open('w', newline='') as fh:
        writer = csv.DictWriter(fh, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        writer.writerows(rows)
    return path


def print_sensitivity_grid(freq_mhz=2450.0):
    headline = '2.5 MSPS BPSK 1/2 (0.75 Mbps)'
    m = MEASURED[headline]
    print(f'\n== Sensitivity table: {headline}, 1x2 MRC (+{MRC_GAIN_DB:.1f} dB), '
          f'{freq_mhz:.0f} MHz free-space range (km) ==')
    print('Rows: fade margin; columns: antenna gain per end; blocks: total TX+RX cable/connector loss')
    for loss in CABLE_LOSS_DB:
        print(f'  cable/connector loss {loss:.0f} dB (total):')
        print('    margin  ' + ''.join(f'{a:>10.0f} dBi' for a in ANTENNA_GAINS_DBI))
        for margin in FADE_MARGINS_DB:
            vals = [
                range_km(freq_mhz, m['loss_reliable_db'] + MRC_GAIN_DB +
                         2.0 * ant - margin - loss)
                for ant in ANTENNA_GAINS_DBI
            ]
            print(f'    {margin:4.0f} dB ' + ''.join(f'{v:10.2f}    ' for v in vals))
    print('\nAll measured modes at 14 dBi per end, fade margin 10/15/20 dB (km):')
    print(f"  {'mode':32s} {'cable':>5s} {'m10':>7s} {'m15':>7s} {'m20':>7s}")
    for name, mv in MEASURED.items():
        for loss in CABLE_LOSS_DB:
            vals = [
                range_km(freq_mhz, mv['loss_reliable_db'] + MRC_GAIN_DB +
                         28.0 - margin - loss)
                for margin in (10.0, 15.0, 20.0)
            ]
            print(f"  {name:32s} {loss:5.0f} " + ' '.join(f'{v:7.2f}' for v in vals))


def print_tables():
    print('== Measured bench sweep (2.495 GHz, 30 dB pad + TX atten, SISO, RX gain 55, CFR ON) ==')
    print(f"{'mode':32s} {'equiv_loss':>10s} {'PER%':>6s} {'frames':>6s} {'fec_rec':>7s} {'drop':>5s}")
    for name, pts in BENCH.items():
        for loss, ok, bad, fr, rec, drop in pts:
            tot = ok + bad
            per = 100.0 * bad / tot if tot else float('nan')
            print(f"{name:32s} {loss:10d} {per:6.2f} {fr:6d} {rec:7d} {drop:5d}")
        print()
    print('== Measured reliable thresholds vs IEEE reference ==')
    print(f"{'mode':32s} {'data':>6s} {'meas_thr':>8s} {'sens':>7s} {'ref':>7s} {'margin':>6s}")
    for name, m in MEASURED.items():
        print(f"{name:32s} {m['data_mbps']:6.2f} {m['loss_reliable_db']:8.1f} {m['sens_dbm']:7.1f} "
              f"{m['ref_sens_dbm']:7.1f} {m['sens_dbm'] - m['ref_sens_dbm']:+6.1f}")
    print('\n== Max range @ 2.45 GHz (km), 1x2 MRC +2.5 dB, reliable-video threshold ==')
    for name, m in MEASURED.items():
        print(name)
        for ant in (0.0, 6.0, 14.0):
            vals = []
            for margin in (0.0, 10.0, 20.0):
                vals.append(range_km(2450.0, m['loss_reliable_db'] + MRC_GAIN_DB + 2.0 * ant - margin))
            print(f"  ant {ant:4.0f} dBi: margin 0/10/20 dB -> {vals[0]:8.2f} / {vals[1]:7.2f} / {vals[2]:6.2f} km")
    print('\n== Max range @ 2.45 GHz, 2.5 MSPS BPSK 1/2 (0 dB antennas, 10 dB margin) vs frequency ==')
    for f in (433.0, 915.0, 2450.0, 5800.0):
        for ant in (0.0, 6.0, 14.0):
            r = range_at(f, MEASURED['2.5 MSPS BPSK 1/2 (0.75 Mbps)']['loss_reliable_db'] + MRC_GAIN_DB,
                         ant_dbi=ant, margin_db=10.0)
            print(f"  {f:6.0f} MHz  ant {ant:2.0f} dBi: {r:8.2f} km")
    print('\n== Modulation candidates (measured OFDM rows + analytical estimates) ==')
    print(f"{'candidate':46s} {'BW':>5s} {'Mbps':>6s} {'sens':>7s} {'loss':>6s} {'hw':>12s}")
    for r in candidate_table():
        print(f"{r['name']:46s} {r['bw_mhz']:5.2f} {r['rate_mbps']:6.3f} "
              f"{r['sens_dbm'] if r['sens_dbm'] is not None else 0:7.1f} "
              f"{r['equiv_loss_siso_db'] if r['equiv_loss_siso_db'] is not None else 0:6.1f} {r['hw'][:12]:>12s}")
    print_sensitivity_grid()


def make_plot(outdir: Path):
    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt
    outdir.mkdir(parents=True, exist_ok=True)
    colors = {'5 MSPS QPSK 1/2 (3.0 Mbps)': '#1f77b4',
              '2.5 MSPS QPSK 1/2 (1.5 Mbps)': '#2ca02c',
              '2.5 MSPS BPSK 1/2 (0.75 Mbps)': '#d62728'}
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(13.5, 5.2), dpi=150)
    for name, pts in BENCH.items():
        xs = [p[0] for p in pts]
        per = [100.0 * p[2] / max(1, p[1] + p[2]) for p in pts]
        ax1.semilogy(xs, [max(v, 0.05) for v in per], 'o-', color=colors[name], lw=1.8, ms=6, label=name)
    ax1.axhline(1.0, color='#94a3b8', ls='--', lw=1.0)
    ax1.set_xlabel('Equivalent path loss (dB, 30 dB pad + TX atten, 0 dBi)')
    ax1.set_ylabel('FCS error rate (%)')
    ax1.set_title('Measured SISO OFDM sensitivity (2.495 GHz, 2.5/5 MSPS, H.265 video)')
    ax1.grid(True, which='both', alpha=0.3); ax1.legend(fontsize=8.5); ax1.set_ylim(0.04, 200)
    ax1.set_xlim(68, 112)
    # range vs antenna gain for each mode at 2.45 GHz, 10 dB fade margin
    ants = np.array([0, 3, 6, 9, 12, 14])
    for name, m in MEASURED.items():
        rng = [range_km(2450.0, m['loss_reliable_db'] + MRC_GAIN_DB + 2.0 * a - 10.0) for a in ants]
        ax2.plot(ants, rng, 'o-', color=colors[name], lw=1.8, ms=5, label=name)
    ax2.axhline(1.0, color='#64748b', ls=':', lw=1.0); ax2.text(0.2, 1.12, '1 km PoC', fontsize=8, color='#475569')
    ax2.axhline(5.0, color='#64748b', ls=':', lw=1.0); ax2.text(0.2, 5.5, '5 km target', fontsize=8, color='#475569')
    ax2.axhline(10.0, color='#64748b', ls=':', lw=1.0); ax2.text(0.2, 10.9, '10 km goal', fontsize=8, color='#475569')
    ax2.set_yscale('log'); ax2.set_yticks([0.5, 1, 2, 5, 10, 20, 50]); ax2.set_yticklabels(['0.5', '1', '2', '5', '10', '20', '50'])
    ax2.set_xlabel('Antenna gain per end (dBi)')
    ax2.set_ylabel('Free-space range (km, 10 dB fade margin)')
    ax2.set_title('Range @ 2.45 GHz: measured thresholds + 1x2 MRC (+2.5 dB)')
    ax2.grid(True, which='both', alpha=0.3); ax2.legend(fontsize=8.5, loc='upper left')
    fig.tight_layout()
    p1 = outdir / 'long-range-review-sensitivity.png'
    fig.savefig(p1); plt.close(fig)

    # candidate comparison: estimated equivalent loss (SISO, dB) vs occupied BW
    fig, ax = plt.subplots(figsize=(12.5, 5.4), dpi=150)
    cand = [r for r in candidate_table() if r['equiv_loss_siso_db'] is not None]
    offsets = {
        'OFDM BPSK 1/2 @2.5 MSPS': (8, 10),
        'OFDM QPSK 1/2 @2.5 MSPS': (10, -18),
        'OFDM QPSK 1/2 @5 MSPS': (-10, -26),
    }
    for r in cand:
        col = '#d62728' if 'measured' in r['name'] else ('#1f77b4' if 'new RTL' in r['hw'] else '#7f7f7f')
        ax.scatter(r['bw_mhz'], r['equiv_loss_siso_db'], color=col, s=55, zorder=5)
        lab = r['name'].replace(' (measured)', '').replace(' (est.)', '')
        off = (4, 4)
        for k, v in offsets.items():
            if lab.startswith(k):
                off = v; break
        ha = 'right' if off[0] < 0 else 'left'
        ax.annotate(lab, xy=(r['bw_mhz'], r['equiv_loss_siso_db']), xytext=off, textcoords='offset points',
                    ha=ha, fontsize=7.6, color='#334155')
    ax.set_xscale('log')
    ax.set_xlabel('Occupied bandwidth (MHz)')
    ax.set_ylabel('Estimated SISO equivalent loss budget (dB, 0 dBi)')
    ax.set_title('Modulation candidates for long-range UAV video — bandwidth vs link budget')
    ax.grid(True, which='both', alpha=0.3)
    ax.text(0.5, 0.97, 'red: measured bench OFDM; blue: new-RTL estimate; grey: other',
            transform=ax.transAxes, ha='center', va='top', fontsize=8.5, color='#475569')
    fig.tight_layout()
    p2 = outdir / 'long-range-review-candidates.png'
    fig.savefig(p2); plt.close(fig)
    print('plots written:', p1, p2)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--plot', default='', help='output directory for PNG charts')
    ap.add_argument('--csv', default='', help='write the full sensitivity table as CSV')
    args = ap.parse_args()
    print_tables()
    if args.csv:
        p = write_sensitivity_csv(Path(args.csv))
        print('\nCSV written:', p)
    if args.plot:
        make_plot(Path(args.plot))


if __name__ == '__main__':
    main()
