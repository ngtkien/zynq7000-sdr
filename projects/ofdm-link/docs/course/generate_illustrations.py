#!/usr/bin/env python3
"""Deterministic SVG illustration generator for the 9-episode RF-to-OFDM course.

Generates clean, publication-grade multi-panel SVG diagrams under `assets/` using
only matplotlib + numpy so every figure can be regenerated offline at any time.
"""
from __future__ import annotations

import math
from pathlib import Path

import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
import matplotlib.patches as mpatches
import numpy as np

ASSETS_DIR = Path(__file__).resolve().parent / 'assets'

plt.rcParams.update({
    'svg.fonttype': 'none',
    'svg.hashsalt': 'zynq7000-sdr-course',
    'font.family': 'DejaVu Sans',
    'font.size': 9.5,
    'axes.titlesize': 10.5,
    'axes.titleweight': 'bold',
    'axes.labelsize': 9.0,
    'axes.edgecolor': '#334155',
    'axes.linewidth': 0.9,
    'grid.color': '#cbd5e1',
    'grid.linestyle': '--',
    'grid.linewidth': 0.6,
    'figure.facecolor': '#ffffff',
    'axes.facecolor': '#f8fafc',
})

C_BLUE = '#2563eb'
C_ORANGE = '#ea580c'
C_GREEN = '#16a34a'
C_RED = '#dc2626'
C_PURPLE = '#7c3aed'
C_TEAL = '#0d9488'
C_SLATE = '#475569'


def _save(fig: plt.Figure, name: str):
    ASSETS_DIR.mkdir(parents=True, exist_ok=True)
    out = ASSETS_DIR / name
    fig.savefig(out, format='svg', bbox_inches='tight', metadata={'Date': None})
    plt.close(fig)
    size_kb = out.stat().st_size / 1024.0
    print(f'GENERATED {name} ({size_kb:.1f} KB)')


def gen_ep01():
    fig, axes = plt.subplots(1, 3, figsize=(14.5, 4.3), gridspec_kw={'wspace': 0.28})

    # Panel A: Orthogonal E / H plane wave
    ax = axes[0]
    z = np.linspace(0, 2.0, 220)
    ex = np.sin(2.0 * np.pi * z)
    ax.plot(z, ex, color=C_BLUE, lw=2.0, label=r'$E_x$ (Vertical E-field, V/m)')
    ax.fill_between(z, 0, ex, color=C_BLUE, alpha=0.10)
    # Draw oblique perspective projection for H_y
    hy = 0.72 * np.sin(2.0 * np.pi * z)
    z_h = z + 0.14 * hy
    y_h = 0.42 * hy
    ax.plot(z_h, y_h, color=C_ORANGE, lw=1.8, linestyle='-', label=r'$H_y$ (Horiz. H-field, $E/\eta_0$)')
    for zk in np.linspace(0.125, 1.875, 8):
        ek = math.sin(2.0 * math.pi * zk)
        ax.annotate('', xy=(zk, ek), xytext=(zk, 0),
                    arrowprops=dict(arrowstyle='->', color=C_BLUE, lw=1.2))
        hk = 0.72 * ek
        ax.annotate('', xy=(zk + 0.14 * hk, 0.42 * hk), xytext=(zk, 0),
                    arrowprops=dict(arrowstyle='->', color=C_ORANGE, lw=1.1, alpha=0.85))
    ax.axhline(0, color=C_SLATE, lw=0.8)
    ax.annotate(r'$+\hat{k}$ (Speed $c$)', xy=(1.98, 0.08), xytext=(1.35, 0.08),
                fontsize=8.5, fontweight='bold', color='#0f172a',
                arrowprops=dict(arrowstyle='->', color='#0f172a', lw=1.4))
    ax.annotate(r'$\lambda_0 = 120.2$ mm @ 2.495 GHz', xy=(0.5, 1.07), xytext=(0.08, 1.15),
                fontsize=8.2, color='#1e293b')
    ax.plot([0.25, 1.25], [1.03, 1.03], color='#0f172a', lw=1.2, marker='|', markersize=7)
    ax.set_ylim(-1.25, 1.32)
    ax.set_xlim(-0.05, 2.1)
    ax.set_xlabel(r'Propagation Distance ($z / \lambda_0$)')
    ax.set_ylabel('Normalized Field Amplitude')
    ax.set_title('A. TEM Wave ($E \\perp H \\perp k$, $\\eta_0 = 377\\,\\Omega$)')
    ax.legend(loc='lower left', fontsize=7.8, framealpha=0.92)
    ax.grid(True)

    # Panel B: Copper skin depth
    ax = axes[1]
    depth_um = np.linspace(0, 8.0, 200)
    c, mu0, sigma = 2.99792458e8, 4e-7 * math.pi, 5.8e7
    ax.axvspan(0, 1.0, color='#fef08a', alpha=0.55, label='Thin Flash Zone (0..1 um)')
    for f_mhz, lbl, col in [
        (433.92, '433.9 MHz (3.18 um)', C_TEAL),
        (915.0, '915 MHz (2.19 um)', C_GREEN),
        (2495.0, '2.495 GHz (1.32 um)', C_BLUE),
        (5800.0, '5.80 GHz (0.87 um)', C_RED),
    ]:
        delta_um = math.sqrt(1.0 / (math.pi * f_mhz * 1e6 * mu0 * sigma)) * 1e6
        ax.plot(depth_um, np.exp(-depth_um / delta_um), color=col, lw=1.9, label=lbl)
    ax.axhline(math.exp(-1), color=C_SLATE, linestyle=':', lw=1.0)
    ax.text(5.2, 0.39, r'$1/e = 36.8\%$', fontsize=8, color=C_SLATE)
    ax.set_xlim(0, 8.0)
    ax.set_ylim(0, 1.04)
    ax.set_xlabel('Depth Into Copper Conductor (um)')
    ax.set_ylabel(r'Normalized Current Density $J(x)/J_0$')
    ax.set_title(r'B. RF Skin Depth: Current Crowding ($J = J_0 e^{-x/\delta_s}$)')
    ax.legend(loc='upper right', fontsize=7.6, framealpha=0.92)
    ax.grid(True)

    # Panel C: Polarization Loss Factor
    ax = axes[2]
    deg = np.linspace(0, 88, 200)
    plf_lin = 10.0 * np.log10(np.maximum(np.cos(np.deg2rad(deg)) ** 2, 1e-4))
    plf_cp = np.full_like(deg, -3.01)
    ax.plot(deg, plf_lin, color=C_BLUE, lw=2.2, label=r'Linear-to-Linear ($\cos^2\psi$)')
    ax.plot(deg, plf_cp, color=C_ORANGE, lw=2.2, linestyle='--', label='Linear-to-Circular (-3.01 dB fixed)')
    ax.scatter([60.0, 85.0], [-6.02, -21.19], color=C_RED, zorder=5, s=36)
    ax.annotate('60 deg bank: -6.0 dB', xy=(60, -6.02), xytext=(22, -10.5),
                arrowprops=dict(arrowstyle='->', color=C_RED, lw=1.0), fontsize=8, color=C_RED)
    ax.annotate('85 deg: -21.2 dB null!', xy=(85, -21.19), xytext=(36, -22.2),
                arrowprops=dict(arrowstyle='->', color=C_RED, lw=1.0), fontsize=8, color=C_RED)
    ax.set_xlim(0, 88)
    ax.set_ylim(-25, 1.5)
    ax.set_xlabel(r'Antenna Roll / Tilt Angle $\psi$ (degrees)')
    ax.set_ylabel('Polarization Loss (dB)')
    ax.set_title('C. Polarization Loss Factor (PLF): Linear vs CP')
    ax.legend(loc='lower left', fontsize=7.8, framealpha=0.92)
    ax.grid(True)

    fig.suptitle('Figure 1.1 — TEM Wave Orthogonality, Copper Skin Depth, and Polarization Loss', fontsize=11.5, fontweight='bold', y=1.02)
    _save(fig, 'ep01_em_wave_skin_polarization.svg')


def gen_ep02():
    fig, axes = plt.subplots(1, 3, figsize=(14.5, 4.3), gridspec_kw={'wspace': 0.28})

    # Panel A: Standing waves along coax
    ax = axes[0]
    z_lam = np.linspace(0, 1.25, 350)  # distance from load in lambda_g
    beta_z = 2.0 * np.pi * z_lam
    for lbl, zl, col, ls in [
        ('Matched 50 Ohm (VSWR 1.0)', 50.0, C_GREEN, '-'),
        ('Dipole 73 Ohm (VSWR 1.46)', 73.0, C_BLUE, '-'),
        ('Mismatched 150 Ohm (VSWR 3.0)', 150.0, C_ORANGE, '-'),
        ('Open/Short |Gamma|=1 (2.0x V!)', 1e6, C_RED, '--'),
    ]:
        g = (zl - 50.0) / (zl + 50.0)
        v_env = np.abs(1.0 + g * np.exp(-2j * beta_z))
        ax.plot(z_lam, v_env, color=col, lw=1.9, ls=ls, label=lbl)
    ax.set_xlim(0, 1.25)
    ax.set_ylim(0, 2.2)
    ax.set_xlabel(r'Distance From Load ($z / \lambda_g$, Load at $0$)')
    ax.set_ylabel(r'Normalized Voltage $|V(z)| / V^+$')
    ax.set_title('A. Coax Standing Waves vs Load Match')
    ax.legend(loc='upper right', fontsize=7.3, framealpha=0.92)
    ax.grid(True)

    # Panel B: Return loss vs VSWR & Mismatch loss
    ax = axes[1]
    rl = np.linspace(2.0, 25.0, 250)
    gmag = 10.0 ** (-rl / 20.0)
    vswr = (1.0 + gmag) / (1.0 - gmag)
    ml = -10.0 * np.log10(1.0 - gmag ** 2)
    ax.plot(rl, vswr, color=C_BLUE, lw=2.1, label='VSWR (:1)')
    ax2 = ax.twinx()
    ax2.plot(rl, ml, color=C_ORANGE, lw=2.0, ls='--', label='Mismatch Loss (dB)')
    ax.axvline(9.54, color=C_RED, ls=':', lw=1.2)
    ax.axvline(14.0, color=C_GREEN, ls=':', lw=1.2)
    ax.text(9.8, 4.9, '9.54 dB\n(VSWR 2:1)', fontsize=7.6, color=C_RED)
    ax.text(14.3, 3.8, '14 dB\n(VSWR 1.5:1)', fontsize=7.6, color=C_GREEN)
    ax.set_xlim(2.0, 25.0)
    ax.set_ylim(1.0, 6.0)
    ax2.set_ylim(0.0, 3.0)
    ax.set_xlabel('Return Loss |S11| (dB) [Higher = Better]')
    ax.set_ylabel('VSWR (:1)', color=C_BLUE)
    ax2.set_ylabel('Mismatch Loss (dB)', color=C_ORANGE)
    ax.set_title('B. Return Loss vs VSWR & Mismatch Loss')
    ax.grid(True)

    # Panel C: Coax attenuation at 2.495 GHz
    ax = axes[2]
    m_len = np.linspace(0, 15.0, 150)
    for lbl, alpha, col in [
        ('RG-316 Pigtail (1.40 dB/m)', 1.40, C_RED),
        ('RG-58 Coax (0.85 dB/m)', 0.85, C_ORANGE),
        ('LMR-400 Coax (0.22 dB/m)', 0.22, C_GREEN),
    ]:
        ax.plot(m_len, alpha * m_len, color=col, lw=2.1, label=lbl)
    ax.axhline(3.0, color=C_SLATE, ls=':', lw=1.0)
    ax.text(0.4, 3.3, '3 dB = 50% power lost!', fontsize=8, color=C_SLATE)
    ax.set_xlim(0, 15.0)
    ax.set_ylim(0, 15.0)
    ax.set_xlabel('Cable Run Length (meters)')
    ax.set_ylabel('Insertion Loss @ 2.495 GHz (dB)')
    ax.set_title('C. Coax Heat Loss vs Length (2.495 GHz)')
    ax.legend(loc='upper left', fontsize=7.6, framealpha=0.92)
    ax.grid(True)

    fig.suptitle('Figure 2.1 — Coax Standing Waves, VSWR/Mismatch Conversion, and 2.495 GHz Feeder Loss', fontsize=11.5, fontweight='bold', y=1.02)
    _save(fig, 'ep02_vswr_standing_waves_matching.svg')


def gen_ep03():
    fig = plt.figure(figsize=(14.5, 4.4))
    gs = fig.add_gridspec(1, 3, wspace=0.30)

    # Panel A: Polar radiation patterns
    ax = fig.add_subplot(gs[0, 0], projection='polar')
    th = np.linspace(-np.pi, np.pi, 400)
    ax.set_theta_zero_location('E')
    # Isotropic 0 dBi, Dipole ~2.15 dBi (cos(th) in E-plane -> 0 on z-axis at pi/2), Yagi narrow
    p_iso = np.full_like(th, 0.0)
    p_dip = 2.15 + 10.0 * np.log10(np.maximum(np.abs(np.cos(th)) ** 2, 1e-3))
    p_omni = 8.0 + 10.0 * np.log10(np.maximum(np.abs(np.cos(th)) ** 8, 1e-3))
    p_dir = 16.0 + 10.0 * np.log10(np.maximum(np.exp(-14.0 * th ** 2) + 0.015 * np.abs(np.sin(4 * th)), 1e-3))
    for pat, col, lbl in [
        (p_iso, C_SLATE, 'Isotropic (0 dBi)'),
        (p_dip, C_TEAL, 'Dipole (2.15 dBi)'),
        (p_omni, C_BLUE, 'Collinear (8 dBi)'),
        (p_dir, C_ORANGE, '16 dBi Directional'),
    ]:
        ax.plot(th, np.maximum(pat, -15.0), color=col, lw=1.7, label=lbl)
    ax.set_ylim(-15, 18)
    ax.set_yticks([-10, 0, 8, 16])
    ax.set_title('A. E-Plane Polar Gain (dBi)', pad=14)
    ax.legend(loc='lower left', bbox_to_anchor=(-0.18, -0.18), fontsize=7.2, ncol=2)

    # Panel B: Field zones for D = 60 cm dish at 2.495 GHz
    ax = fig.add_subplot(gs[0, 1])
    lam = 2.99792458e8 / 2.495e9
    d_vals = np.logspace(-1, 1.5, 200)
    r_react = 0.62 * math.sqrt((0.6 ** 3) / lam)
    r_ff = 2.0 * (0.6 ** 2) / lam
    ax.axvspan(0.1, r_react, color='#fecaca', alpha=0.55, label=f'Reactive Near (< {r_react:.2f} m)')
    ax.axvspan(r_react, r_ff, color='#fef08a', alpha=0.55, label=f'Fresnel Near ({r_react:.2f}..{r_ff:.1f} m)')
    ax.axvspan(r_ff, 31.6, color='#bbf7d0', alpha=0.45, label=f'Fraunhofer Far (>= {r_ff:.1f} m)')
    # Illustrate 1/r^3 vs 1/r^2 vs 1/r total field envelope decay
    e_norm = np.sqrt((r_react / d_vals) ** 6 + (r_react / d_vals) ** 4 + (r_ff / d_vals) ** 2)
    ax.loglog(d_vals, e_norm, color=C_BLUE, lw=2.2, label='Total Field Magnitude |E(r)|')
    ax.axvline(r_ff, color=C_GREEN, ls='--', lw=1.3)
    ax.text(r_ff * 1.1, 20.0, r'$R_{\mathrm{FF}} = 2D^2/\lambda$' + f'\n= {r_ff:.1f} m!', fontsize=8, color='#14532d', fontweight='bold')
    ax.set_xlim(0.1, 31.6)
    ax.set_xlabel('Distance r From 60 cm 2.495 GHz Dish (m)')
    ax.set_ylabel('Relative Field Strength |E|')
    ax.set_title('B. Near-Field vs Fraunhofer Far-Field Zones')
    ax.legend(loc='upper right', fontsize=7.2, framealpha=0.92)
    ax.grid(True, which='both')

    # Panel C: Frequency Paradox Resolved
    ax = fig.add_subplot(gs[0, 2])
    freqs = np.linspace(400.0, 6000.0, 200)
    p_dip_db = -20.0 * np.log10(freqs / 915.0)
    # 60 cm dish gain goes as f^2 on BOTH ends -> Pr_dish ~ f^2 relative to 915 MHz!
    p_dish_db = +20.0 * np.log10(freqs / 915.0)
    ax.plot(freqs / 1000.0, p_dip_db, color=C_BLUE, lw=2.2, label=r'Fixed-Gain 2.15 dBi Dipoles ($P_r \propto 1/f^2$)')
    ax.plot(freqs / 1000.0, p_dish_db, color=C_ORANGE, lw=2.2, label=r'Fixed 60 cm Dishes ($P_r \propto f^2$ in LOS!)')
    ax.scatter([0.915, 2.495], [0.0, -8.71], color=C_BLUE, s=36, zorder=5)
    ax.annotate('-8.7 dB dipole drop\n(915M -> 2.495G)', xy=(2.495, -8.71), xytext=(2.8, -12.5),
                arrowprops=dict(arrowstyle='->', color=C_BLUE), fontsize=7.8, color=C_BLUE)
    ax.annotate('2.495G Dish HPBW 14 deg\n5.8G Dish HPBW 6 deg!', xy=(5.5, 15.5), xytext=(2.4, 12.0),
                arrowprops=dict(arrowstyle='->', color=C_ORANGE), fontsize=7.8, color=C_ORANGE)
    ax.axhline(0, color=C_SLATE, ls=':', lw=0.9)
    ax.set_xlim(0.4, 6.0)
    ax.set_ylim(-18, 19)
    ax.set_xlabel('Carrier Frequency f (GHz)')
    ax.set_ylabel('Relative Received Power vs 915 MHz (dB)')
    ax.set_title('C. Frequency Paradox Solved (Aperture vs Gain)')
    ax.legend(loc='lower left', fontsize=7.2, framealpha=0.92)
    ax.grid(True)

    fig.suptitle('Figure 3.1 — Antenna Patterns, Far-Field Zones, and the Effective Aperture Frequency Tradeoff', fontsize=11.5, fontweight='bold', y=1.02)
    _save(fig, 'ep03_antenna_patterns_zones_aperture.svg')


def gen_ep04():
    fig, axes = plt.subplots(1, 3, figsize=(14.5, 4.3), gridspec_kw={'wspace': 0.28})

    # Panel A: 5 km Fresnel zone + 4/3 earth bulge
    ax = axes[0]
    x_km = np.linspace(0, 5.0, 200)
    x_m = x_km * 1000.0
    bulge = (x_km * (5.0 - x_km)) / (2.0 * 8.5)  # k=4/3 earth curvature height m (1000^2/(2*8500e3)=1/17)
    r1_2495 = np.sqrt((2.99792458e8 / 2.495e9) * np.maximum(x_m * (5000.0 - x_m) / 5000.0, 0.0))
    r1_915 = np.sqrt((2.99792458e8 / 915e6) * np.maximum(x_m * (5000.0 - x_m) / 5000.0, 0.0))
    mast = 14.0
    ax.plot(x_km, bulge, color='#78350f', lw=1.8, label='4/3 Earth Terrain Bulge (+0.37 m mid)')
    ax.fill_between(x_km, 0, bulge, color='#d6d3d1', alpha=0.6)
    ax.plot([0, 5.0], [mast, mast], color='#0f172a', lw=1.6, label='Optical LOS Ray (14 m masts)')
    ax.plot(x_km, mast - 0.6 * r1_2495, color=C_BLUE, lw=1.7, label='0.6 r1 Boundary @ 2.495 GHz (6.7 m clear)')
    ax.plot(x_km, mast - r1_2495, color=C_BLUE, lw=1.1, ls=':', label='Full r1 @ 2.495 GHz (12.2 m)')
    ax.plot(x_km, mast - 0.6 * r1_915, color=C_ORANGE, lw=1.7, ls='--', label='0.6 r1 Boundary @ 915 MHz (1.9 m clear)')
    ax.set_xlim(0, 5.0)
    ax.set_ylim(0, 18.0)
    ax.set_xlabel('Distance Along 5 km Path (km)')
    ax.set_ylabel('Height Above Sea Tangent (m)')
    ax.set_title('A. 5 km First Fresnel Clearance vs Frequency')
    ax.legend(loc='upper right', fontsize=7.0, framealpha=0.92)
    ax.grid(True)

    # Panel B: Two-Ray ground bounce vs Friis
    ax = axes[1]
    lam = 2.99792458e8 / 2.495e9
    d = np.logspace(np.log10(25.0), np.log10(15000.0), 500)
    fspl = 20.0 * np.log10(4.0 * np.pi * d / lam)
    ax.plot(d, fspl, color=C_SLATE, lw=2.0, ls='--', label='Free-Space Friis (20 dB/dec)')
    for h, col, lbl in [(1.5, C_RED, 'Two-Ray h=1.5 m (dc=75 m)'), (6.0, C_GREEN, 'Two-Ray h=6.0 m (dc=1.2 km)')]:
        r2 = np.hypot(d, 2.0 * h)
        g_two = np.abs(1.0 / d - np.exp(-1j * 2.0 * np.pi * (r2 - d) / lam) / r2) ** 2
        pl_two = -10.0 * np.log10(np.maximum(((lam / (4.0 * np.pi)) ** 2) * g_two, 1e-18))
        ax.plot(d, pl_two, color=col, lw=1.5, label=lbl, alpha=0.9)
    ax.set_xscale('log')
    ax.set_xlim(25, 15000)
    ax.set_ylim(60, 165)
    ax.set_xlabel('Link Distance d (meters, log scale)')
    ax.set_ylabel('Total Path Loss (dB) [Lower = Better]')
    ax.set_title('B. Two-Ray Breakpoint & 1/d^4 Cliff')
    ax.legend(loc='upper left', fontsize=7.4, framealpha=0.92)
    ax.grid(True, which='both')

    # Panel C: Frequency-selective multipath channel
    ax = axes[2]
    f_mhz = np.linspace(-2.5, 2.5, 600)
    tau = 0.8e-6
    H = 1.0 + 0.88 * np.exp(-1j * 2.0 * np.pi * (f_mhz * 1e6) * tau)
    h_db = 20.0 * np.log10(np.maximum(np.abs(H), 1e-3))
    ax.plot(f_mhz, h_db, color=C_BLUE, lw=1.9, label=r'$|H(f)|$ (0.8 us echo -> 1.25 MHz notches)')
    # Highlight one 78.125 kHz OFDM subcarrier
    ax.axvspan(0.25, 0.25 + 0.078125, color=C_GREEN, alpha=0.45, label='One 5 MSPS Subcarrier (78.1 kHz, ~Flat)')
    ax.set_xlim(-2.5, 2.5)
    ax.set_ylim(-22, 8)
    ax.set_xlabel('Baseband Offset Frequency (MHz)')
    ax.set_ylabel('Channel Magnitude |H(f)| (dB)')
    ax.set_title('C. Selective Notches vs Flat OFDM Subcarrier')
    ax.legend(loc='lower right', fontsize=7.2, framealpha=0.92)
    ax.grid(True)

    fig.suptitle('Figure 4.1 — Fresnel Zone Ellipsoid, Two-Ray Ground Reflection, and Selective Fading', fontsize=11.5, fontweight='bold', y=1.02)
    _save(fig, 'ep04_fresnel_tworay_multipath.svg')


def gen_ep05():
    fig, axes = plt.subplots(1, 3, figsize=(14.5, 4.3), gridspec_kw={'wspace': 0.28})

    # Panel A: Zero-IF asymmetric OFDM spectrum + DC spike + image mirror
    ax = axes[0]
    k = np.arange(-32, 32)
    spec = np.full(64, -55.0)
    rng = np.random.default_rng(5)
    for idx in range(64):
        kv = k[idx]
        if -26 <= kv <= -1:
            spec[idx] = -24.0 + rng.uniform(-2.0, 2.0)  # Lower half modulated stronger
        elif 1 <= kv <= 26:
            spec[idx] = -32.0 + rng.uniform(-2.0, 2.0)  # Asymmetric upper half!
    # Mirror leakage from -14 onto +14 if uncompensated (-27 dB down)
    spec[k == 14] = -26.0
    spec[k == 0] = -10.0  # LO DC spike
    f_k = k * 78.125 / 1000.0
    ax.step(f_k, spec, where='mid', color=C_BLUE, lw=1.7, label='Asymmetric OFDM Spectrum')
    ax.annotate('Zero-IF DC Spike\n(dfe_dc_blocker)', xy=(0.0, -10.0), xytext=(0.45, -13.0),
                arrowprops=dict(arrowstyle='->', color=C_RED), fontsize=7.6, color=C_RED)
    ax.annotate('I/Q Image Ghost (+14)\n(dfe_iq_comp +80dB IRR)', xy=(14 * 0.078125, -26.0), xytext=(0.7, -21.0),
                arrowprops=dict(arrowstyle='->', color=C_ORANGE), fontsize=7.5, color=C_ORANGE)
    ax.set_xlim(-2.5, 2.5)
    ax.set_ylim(-60, -5)
    ax.set_xlabel('Baseband Frequency @ 5 MSPS (MHz)')
    ax.set_ylabel('Normalized PSD (dBFS)')
    ax.set_title('A. Asymmetric I+jQ Spectrum & Zero-IF Artifacts')
    ax.grid(True)

    # Panel B: Friis Cascaded NF (Masthead LNA vs Desk LNA)
    ax = axes[1]
    stages = ['Antenna', 'After Stage 1\n(Coax vs LNA)', 'After Stage 2\n(LNA vs Coax)', 'AD9361 RX\nInput']
    x = np.arange(len(stages))
    # Setup A: Coax first (2.2 dB loss), Desk LNA (NF=1.2, G=20), AD (NF=3.5) -> NF_tot = 3.44 dB
    # Plot SNR degradation vs ideal kTB = 0 dB NF!
    snr_wrong = [0.0, -2.20, -3.37, -3.44]
    snr_right = [0.0, -1.20, -1.23, -1.29]
    ax.plot(x, snr_wrong, 'o-', color=C_RED, lw=2.2, markersize=6, label='Wrong: Coax -> Desk LNA (NF = 3.44 dB)')
    ax.plot(x, snr_right, 's-', color=C_GREEN, lw=2.2, markersize=6, label='Right: Masthead LNA -> Coax (NF = 1.29 dB)')
    ax.annotate('+2.15 dB Free SNR!', xy=(3, -1.29), xytext=(1.6, -0.45),
                arrowprops=dict(arrowstyle='->', color=C_GREEN), fontsize=8.2, fontweight='bold', color=C_GREEN)
    ax.set_xticks(x)
    ax.set_xticklabels(stages, fontsize=7.8)
    ax.set_ylim(-4.2, 0.4)
    ax.set_ylabel('Cumulative SNR Degradation (-NF, dB)')
    ax.set_title('B. Cascaded Noise Figure: Where to Put the LNA')
    ax.legend(loc='lower left', fontsize=7.2, framealpha=0.92)
    ax.grid(True)

    # Panel C: Cartesian Box vs Polar CORDIC CFR clipping
    ax = axes[2]
    t_ang = np.linspace(0, 2 * np.pi, 200)
    r_clip = 0.72
    ax.plot(r_clip * np.cos(t_ang), r_clip * np.sin(t_ang), color=C_GREEN, lw=2.2, label='Polar CORDIC CFR (Phase Exact, 2.0% EVM)')
    box = r_clip / math.sqrt(2.0)
    ax.plot([-box, box, box, -box, -box], [-box, -box, box, box, -box], color=C_RED, lw=2.0, ls='--', label='Cartesian Box Clip (Phase Skew, 6.6% EVM)')
    z_raw = 0.96 * np.exp(1j * np.deg2rad(25.0))
    z_pol = r_clip * np.exp(1j * np.deg2rad(25.0))
    z_crt = min(box, z_raw.real) + 1j * min(box, z_raw.imag)
    ax.scatter([z_raw.real, z_pol.real, z_crt.real], [z_raw.imag, z_pol.imag, z_crt.imag],
               c=[C_SLATE, C_GREEN, C_RED], s=48, zorder=6)
    ax.plot([0, z_raw.real], [0, z_raw.imag], color=C_SLATE, lw=1.0, ls=':')
    ax.plot([0, z_crt.real], [0, z_crt.imag], color=C_RED, lw=1.2)
    ax.text(z_raw.real - 0.14, z_raw.imag + 0.06, 'Peak', fontsize=7.8, color=C_SLATE)
    ax.text(z_pol.real - 0.24, z_pol.imag - 0.12, 'Polar', fontsize=7.8, color=C_GREEN, fontweight='bold')
    ax.text(z_crt.real + 0.03, z_crt.imag - 0.05, 'Box\n(Angle skew!)', fontsize=7.5, color=C_RED)
    ax.set_aspect('equal')
    ax.set_xlim(-1.05, 1.05)
    ax.set_ylim(-1.05, 1.05)
    ax.set_xlabel('Normalized I')
    ax.set_ylabel('Normalized Q')
    ax.set_title('C. Polar CFR vs Cartesian Clipping')
    ax.legend(loc='lower center', fontsize=7.1, framealpha=0.92)
    ax.grid(True)

    fig.suptitle('Figure 5.1 — AD9361 Zero-IF Baseband Artifacts, LNA Placement, and Polar CORDIC CFR', fontsize=11.5, fontweight='bold', y=1.02)
    _save(fig, 'ep05_zeroif_nf_cfr_iq.svg')


def gen_ep06():
    fig, axes = plt.subplots(2, 2, figsize=(13.0, 7.8), gridspec_kw={'wspace': 0.25, 'hspace': 0.34})

    # Panel A: Orthogonal sinc subcarriers
    ax = axes[0, 0]
    f_bins = np.linspace(-3.5, 3.5, 500)
    cols = [C_SLATE, C_BLUE, C_GREEN, C_ORANGE, C_PURPLE]
    for idx, center in enumerate([-2, -1, 0, 1, 2]):
        y = np.abs(np.sinc(f_bins - center))
        ax.plot(f_bins, y, color=cols[idx], lw=1.8 if center != 0 else 2.4, label=f'Subcarrier k={center:+d}' if abs(center) <= 1 else None)
    ax.scatter([-2, -1, 1, 2], [0, 0, 0, 0], color=C_GREEN, s=36, zorder=6, label='Zero ICI @ neighbor peaks!')
    ax.annotate('All neighbors hit\nEXACT ZERO here!', xy=(1.0, 0.0), xytext=(1.35, 0.42),
                arrowprops=dict(arrowstyle='->', color='#0f172a'), fontsize=8, fontweight='bold')
    ax.set_xlim(-3.5, 3.5)
    ax.set_ylim(-0.04, 1.08)
    ax.set_xlabel(r'Frequency Offset ($f / \Delta f$, $\Delta f = F_s/64$)')
    ax.set_ylabel('|Sinc Spectrum|')
    ax.set_title('A. Orthogonal OFDM Subcarriers (Spacing = 1/T_FFT)')
    ax.legend(loc='upper right', fontsize=7.5, framealpha=0.92)
    ax.grid(True)

    # Panel B: STF lag-16 plateau vs Dual LTF peaks 64 apart
    ax = axes[0, 1]
    n = np.arange(0, 320)
    stf_plat = np.clip(0.95 / (1.0 + np.exp(-(n - 35) / 5.0)) - 0.92 / (1.0 + np.exp(-(n - 165) / 5.0)), 0.04, 0.96)
    stf_plat += 0.03 * np.sin(n * 0.4)
    lts_corr = 0.08 * np.abs(np.cos(n * 0.3)) + 0.92 * np.exp(-((n - 208.0) / 1.5) ** 2) + 0.94 * np.exp(-((n - 272.0) / 1.5) ** 2)
    ax.plot(n, stf_plat, color=C_ORANGE, lw=1.9, label='STF Lag-16 AutoCorr (Flat Plateau!)')
    ax.plot(n, lts_corr, color=C_BLUE, lw=2.0, label='LTF Matched Filter (Twin Peaks 64 apart)')
    ax.scatter([208, 272], [0.99, 1.00], color=C_RED, zorder=6, s=42)
    ax.annotate('Exact 64-sample\ntwin lock! (T1 / T2)', xy=(272, 1.0), xytext=(165, 0.80),
                arrowprops=dict(arrowstyle='->', color=C_RED), fontsize=8, fontweight='bold', color=C_RED)
    ax.set_xlim(0, 320)
    ax.set_ylim(0, 1.15)
    ax.set_xlabel('Sample Index (4x STF/LTF Preamble)')
    ax.set_ylabel('Normalized Correlation')
    ax.set_title('B. Why Dual-LTF Beats STF Plateau for FFT Timing')
    ax.legend(loc='lower right', fontsize=7.5, framealpha=0.92)
    ax.grid(True)

    # Panels C & D: Real 16-QAM OFDM simulation without vs with SFO/EQ
    rng = np.random.default_rng(17)
    N, N_cp, n_syms = 64, 16, 4
    active = np.array([k for k in range(-26, 27) if k != 0])
    bins_idx = active % N
    pts = np.array([-3, -1, 1, 3]) / np.sqrt(10.0)
    X_ltf = rng.choice([-1.0, 1.0], size=len(active))
    X_data = rng.choice(pts, (n_syms, len(active))) + 1j * rng.choice(pts, (n_syms, len(active)))
    h = np.array([1.0, 0, 0, 0, 0, 0, 0, 0, 0.55 * np.exp(-0.7j)])
    out = []
    for s in [X_ltf] + list(X_data):
        fd = np.zeros(N, dtype=np.complex128)
        fd[bins_idx] = s
        td = np.fft.ifft(fd) * np.sqrt(N)
        out.append(np.concatenate([td[N - N_cp:], td]))
    tx = np.concatenate(out)
    rx = np.convolve(tx, h)[:len(tx)] + 0.025 * (rng.standard_normal(len(tx)) + 1j * rng.standard_normal(len(tx)))
    step = N + N_cp
    H_hat = (np.fft.fft(rx[N_cp:step])[bins_idx] / np.sqrt(N)) / X_ltf

    raw_syms, clean_syms = [], []
    p_mask = np.isin(active, [-21, -7, 7, 21])
    for m in range(1, n_syms + 1):
        Y = (np.fft.fft(rx[m * step + N_cp:(m + 1) * step])[bins_idx] / np.sqrt(N)) * np.exp(1j * 0.0075 * active * m)
        raw_syms.append(Y)
        Y_eq = Y / H_hat
        ph = np.unwrap(np.angle(Y_eq[p_mask] / X_data[m - 1, p_mask]))
        slope = np.polyfit(active[p_mask], ph, 1)[0]
        clean_syms.append(Y_eq * np.exp(-1j * slope * active))
    raw_c = np.concatenate(raw_syms)
    clean_c = np.concatenate(clean_syms)

    ax = axes[1, 0]
    ax.plot(raw_c.real, raw_c.imag, 'o', markersize=2.5, alpha=0.55, color=C_RED)
    ax.axhline(0, color=C_SLATE, lw=0.6)
    ax.axvline(0, color=C_SLATE, lw=0.6)
    ax.set_aspect('equal')
    ax.set_xlim(-1.8, 1.8)
    ax.set_ylim(-1.8, 1.8)
    ax.set_xlabel('In-Phase (I)')
    ax.set_ylabel('Quadrature (Q)')
    ax.set_title('C. Without LS EQ + Pilot SFO Loop (Undecodable Rings)')
    ax.grid(True)

    ax = axes[1, 1]
    ax.plot(clean_c.real, clean_c.imag, 'o', markersize=2.6, alpha=0.70, color=C_BLUE)
    ax.axhline(0, color=C_SLATE, lw=0.6)
    ax.axvline(0, color=C_SLATE, lw=0.6)
    ax.set_aspect('equal')
    ax.set_xlim(-1.8, 1.8)
    ax.set_ylim(-1.8, 1.8)
    ax.set_xlabel('In-Phase (I)')
    ax.set_ylabel('Quadrature (Q)')
    ax.set_title('D. After LTF LS EQ + Pilot CPE/SFO Loop (Clean 16-QAM!)')
    ax.grid(True)

    fig.suptitle('Figure 6.1 — OFDM Subcarrier Orthogonality, Dual-LTF Sync, and SFO Constellation Recovery', fontsize=11.5, fontweight='bold', y=0.98)
    _save(fig, 'ep06_ofdm_cp_sync_cfo_sfo.svg')


def gen_ep07():
    fig, axes = plt.subplots(1, 3, figsize=(14.5, 4.3), gridspec_kw={'wspace': 0.28})

    # Panel A: 52-subcarrier notches + MRC envelope
    ax = axes[0]
    k = np.array([kv for kv in range(-26, 27) if kv != 0])
    h0 = 1.0 - 0.92 * np.exp(-((k + 9.0) / 3.8) ** 2) - 0.55 * np.exp(-((k - 18.0) / 3.2) ** 2)
    h1 = 1.0 - 0.90 * np.exp(-((k - 13.0) / 4.0) ** 2) - 0.45 * np.exp(-((k + 21.0) / 3.0) ** 2)
    h_mrc = np.sqrt(h0 ** 2 + h1 ** 2)
    ax.plot(k, 20 * np.log10(np.maximum(h0, 0.05)), color=C_BLUE, lw=1.7, label='|H0[k]| (RX1A: -22 dB notch @ k=-9)')
    ax.plot(k, 20 * np.log10(np.maximum(h1, 0.05)), color=C_ORANGE, lw=1.7, label='|H1[k]| (RX2A: -20 dB notch @ k=+13)')
    ax.plot(k, 20 * np.log10(h_mrc), color=C_GREEN, lw=2.3, label=r'Combined MRC $\sqrt{|H_0|^2 + |H_1|^2}$')
    ax.set_xlim(-26, 26)
    ax.set_ylim(-25, 6)
    ax.set_xlabel('Active OFDM Subcarrier Index k')
    ax.set_ylabel('Effective Channel Gain (dB)')
    ax.set_title('A. Per-Subcarrier 1x2 MRC Fills Deep Fades')
    ax.legend(loc='lower right', fontsize=7.0, framealpha=0.92)
    ax.grid(True)

    # Panel B: Bar chart comparing SISO, Un-whitened MRC, Whitened MRC
    ax = axes[1]
    cases = ['Equal LOS\n(Same Noise)', '.200 Bug:\nRX2A +12dB Noise', 'RX1A Deep Fade\n(-25 dB Notch)']
    x = np.arange(len(cases))
    w = 0.25
    siso_vals = [19.9, 25.0, -5.1]
    unwhite_vals = [23.0, 18.7, 20.1]
    white_vals = [23.0, 25.3, 20.1]
    ax.bar(x - w, siso_vals, width=w, color=C_SLATE, label='SISO (RX1A only)')
    ax.bar(x, unwhite_vals, width=w, color=C_RED, label='Un-Whitened MRC (sigma0=sigma1)')
    ax.bar(x + w, white_vals, width=w, color=C_GREEN, label='Noise-Whitened ML MRC')
    ax.annotate('-6.3 dB loss!', xy=(1.0, 18.7), xytext=(0.45, 11.5),
                arrowprops=dict(arrowstyle='->', color=C_RED), fontsize=8, fontweight='bold', color=C_RED)
    ax.annotate('+25 dB rescue!', xy=(2.0 + w, 20.1), xytext=(1.42, 26.2),
                arrowprops=dict(arrowstyle='->', color=C_GREEN), fontsize=8, fontweight='bold', color=C_GREEN)
    ax.axhline(6.5, color=C_ORANGE, ls='--', lw=1.2, label='QPSK 1/2 Decode Threshold (6.5 dB)')
    ax.set_xticks(x)
    ax.set_xticklabels(cases, fontsize=7.7)
    ax.set_ylim(-8, 31)
    ax.set_ylabel('Post-Combining SNR (dB)')
    ax.set_title('B. Why Whitening Saves .200 Asymmetric Noise')
    ax.legend(loc='lower right', fontsize=7.0, framealpha=0.92)
    ax.grid(True, axis='y')

    # Panel C: C3 (SISO fade) vs C4 (MRC) scatter
    ax = axes[2]
    rng = np.random.default_rng(77)
    qpsk = (rng.choice([-1, 1], 140) + 1j * rng.choice([-1, 1], 140)) / math.sqrt(2.0)
    c3 = qpsk + 0.65 * (rng.standard_normal(140) + 1j * rng.standard_normal(140))
    c4 = qpsk + 0.09 * (rng.standard_normal(140) + 1j * rng.standard_normal(140))
    ax.plot(c3.real, c3.imag, 'o', markersize=3.0, alpha=0.45, color=C_RED, label='C3: SISO RX1A During Fade (Lost)')
    ax.plot(c4.real, c4.imag, 'o', markersize=3.2, alpha=0.85, color=C_GREEN, label='C4: 1x2 Whitened MRC (Locked!)')
    ax.axhline(0, color=C_SLATE, lw=0.6)
    ax.axvline(0, color=C_SLATE, lw=0.6)
    ax.set_aspect('equal')
    ax.set_xlim(-1.8, 1.8)
    ax.set_ylim(-1.8, 1.8)
    ax.set_xlabel('In-Phase (I)')
    ax.set_ylabel('Quadrature (Q)')
    ax.set_title('C. Scope Comparison: C3 (Fade) vs C4 (MRC)')
    ax.legend(loc='lower center', fontsize=7.3, framealpha=0.92)
    ax.grid(True)

    fig.suptitle('Figure 7.1 — Per-Subcarrier 1x2 MRC, Asymmetric Noise Whitening, and C3-vs-C4 Recovery', fontsize=11.5, fontweight='bold', y=1.02)
    _save(fig, 'ep07_mimo_mrc_whitening.svg')


def gen_ep08():
    fig, axes = plt.subplots(1, 3, figsize=(14.5, 4.4), gridspec_kw={'wspace': 0.28})

    # Panel A: GF(256) K=6, M=3 packet recovery schematic
    ax = axes[0]
    ax.set_xlim(0, 10)
    ax.set_ylim(0, 10)
    ax.axis('off')
    ax.set_title('A. Cauchy GF(256) (K=6, M=3) Zero-ARQ Recovery')
    pkt_cols = [
        ('D0\n188B', False), ('D1\n188B', True), ('D2\n188B', False), ('D3\n188B', True),
        ('D4\n188B', True), ('D5\n188B', True), ('P0\nGF256', True), ('P1\nGF256', False), ('P2\nGF256', True),
    ]
    for i, (txt, ok) in enumerate(pkt_cols):
        y = 8.6 - i * 0.92
        fc = '#dcfce7' if ok else '#fee2e2'
        ec = C_GREEN if ok else C_RED
        status = 'FCS OK' if ok else 'LOST (Fade)'
        rect = mpatches.FancyBboxPatch((0.3, y), 3.3, 0.72, boxstyle='round,pad=0.05', fc=fc, ec=ec, lw=1.3)
        ax.add_patch(rect)
        ax.text(1.95, y + 0.36, f'{txt.replace(chr(10), " ")}  [{status}]', ha='center', va='center', fontsize=7.6, color='#0f172a', fontweight='bold' if not ok else 'normal')

    ax.annotate('', xy=(5.6, 5.2), xytext=(3.8, 5.2), arrowprops=dict(arrowstyle='->', color=C_BLUE, lw=2.4))
    ax.text(4.7, 5.85, 'Any 6 of 9\nSolve Rank-6\nMatrix', ha='center', fontsize=7.8, color=C_BLUE, fontweight='bold')
    box_rec = mpatches.FancyBboxPatch((5.7, 2.2), 4.0, 5.6, boxstyle='round,pad=0.12', fc='#eff6ff', ec=C_BLUE, lw=1.8)
    ax.add_patch(box_rec)
    ax.text(7.7, 6.7, 'OlrvBlockAssembler', ha='center', fontsize=8.8, fontweight='bold', color=C_BLUE)
    ax.text(7.7, 5.0, 'Recovers EXACT:\nD0..D5 (1,128 B)\nZero ARQ Retries!\nHandles 33.3% Loss', ha='center', va='center', fontsize=8.2, color='#0f172a')
    ax.text(7.7, 2.9, '-> FFmpeg 720p\nMPEG-TS Decoder', ha='center', fontsize=8.0, fontweight='bold', color=C_TEAL)

    # Panel B: 4-quadrant field fault signatures
    ax = axes[1]
    rng = np.random.default_rng(88)
    ax.set_xlim(-2.2, 2.2)
    ax.set_ylim(-2.2, 2.2)
    ax.axhline(0, color='#0f172a', lw=1.2)
    ax.axvline(0, color='#0f172a', lw=1.2)
    # Q2 top-left: Healthy QPSK
    c_ok = (rng.choice([-1, 1], 80) + 1j * rng.choice([-1, 1], 80)) * 0.35 + 0.04 * (rng.standard_normal(80) + 1j * rng.standard_normal(80))
    ax.scatter(c_ok.real - 1.1, c_ok.imag + 1.1, s=10, color=C_GREEN)
    ax.text(-1.1, 2.0, 'Healthy Lock (Tight)', ha='center', fontsize=8, fontweight='bold', color=C_GREEN)
    # Q1 top-right: C1 Box Clip
    c_box = np.clip(rng.uniform(-1.3, 1.3, 120), -0.65, 0.65) + 1j * np.clip(rng.uniform(-1.3, 1.3, 120), -0.65, 0.65)
    ax.scatter(c_box.real + 1.1, c_box.imag + 1.1, s=9, color=C_RED, alpha=0.7)
    ax.text(1.1, 2.0, 'C1 ADC Clip (Lower rx_gain)', ha='center', fontsize=7.8, fontweight='bold', color=C_RED)
    # Q3 bottom-left: Angular arc (CFO/SFO phase drift)
    ang = np.linspace(-0.55, 0.55, 80) + rng.choice([0.78, 2.35, -0.78, -2.35], 80)
    c_arc = 0.52 * np.exp(1j * ang) + 0.02 * (rng.standard_normal(80) + 1j * rng.standard_normal(80))
    ax.scatter(c_arc.real - 1.1, c_arc.imag - 1.1, s=9, color=C_ORANGE)
    ax.text(-1.1, -2.12, 'Angular Arc (CFO/Phase Noise)', ha='center', fontsize=7.8, fontweight='bold', color=C_ORANGE)
    # Q4 bottom-right: Radial smudge (PA comp / Low SNR)
    c_rad = (rng.choice([-1, 1], 100) + 1j * rng.choice([-1, 1], 100)) * 0.35 + 0.20 * (rng.standard_normal(100) + 1j * rng.standard_normal(100))
    ax.scatter(c_rad.real + 1.1, c_rad.imag - 1.1, s=9, color=C_PURPLE, alpha=0.75)
    ax.text(1.1, -2.12, 'Radial Blob (Low SNR / PA Sat)', ha='center', fontsize=7.8, fontweight='bold', color=C_PURPLE)
    ax.set_xticks([])
    ax.set_yticks([])
    ax.set_title('B. GUI Scope Field Fault Playbook (C1 & C4)')

    # Panel C: Link budget waterfall 1 / 5 / 15 km
    ax = axes[2]
    stages_lb = ['TX PA\nOut', 'After TX Ant\n-Feed', '1 km\n2.495G', '5 km\n2.495G', '15 km\n915M']
    x_lb = np.arange(len(stages_lb))
    # TX=20/27/30 dBm realistic curves
    p_1km = [20.0, 20.0 - 1.5 + 14.0, -100.38 + 32.5 + 13.5, -999, -999]
    y_vals = [-67.4, -57.4, -51.2]
    dist_lbls = ['1 km (2.495G)\n+20 dBm, 6/14 dBi', '5 km (2.495G)\n+27 dBm, 16/16 dBi', '15 km (915M)\n+30 dBm, 18/18 dBi']
    x_b = np.arange(3)
    ax.bar(x_b, np.array(y_vals) - (-105.0), bottom=-105.0, width=0.52, color=[C_BLUE, C_TEAL, C_GREEN], alpha=0.85)
    ax.axhline(-99.8, color=C_RED, lw=2.0, ls='--', label='2.5 MSPS QPSK+GF256 Sens (-99.8 dBm)')
    ax.axhline(-96.8, color=C_ORANGE, lw=1.4, ls=':', label='5 MSPS Sens (-96.8 dBm)')
    for xi, yi, mrg in zip(x_b, y_vals, ['+29.4 dB\nMargin', '+42.4 dB\nMargin', '+48.6 dB\nMargin']):
        ax.text(xi, yi + 1.8, f'Pr = {yi:.1f} dBm\n({mrg})', ha='center', va='bottom', fontsize=7.7, fontweight='bold', color='#0f172a')
    ax.set_xticks(x_b)
    ax.set_xticklabels(dist_lbls, fontsize=7.6)
    ax.set_ylim(-106, -32)
    ax.set_ylabel('Received Signal Level Pr (dBm)')
    ax.set_title('C. 1 / 5 / 15 km Received Power vs Sensitivity')
    ax.legend(loc='lower right', fontsize=7.0, framealpha=0.92)
    ax.grid(True, axis='y')

    fig.suptitle('Figure 8.1 — GF(256) Zero-ARQ Recovery, GUI Scope Fault Matrix, and 1/5/15 km Link Margins', fontsize=11.5, fontweight='bold', y=1.02)
    _save(fig, 'ep08_gf256_scopes_link_budget.svg')


def gen_ep09():
    fig, ax = plt.subplots(figsize=(15.0, 6.8))
    ax.set_xlim(0, 100)
    ax.set_ylim(0, 54)
    ax.axis('off')

    def box(x, y, w, h, title, body, fc, ec, tcol='#0f172a'):
        p = mpatches.FancyBboxPatch((x, y), w, h, boxstyle='round,pad=0.35', fc=fc, ec=ec, lw=1.7)
        ax.add_patch(p)
        ax.text(x + w / 2, y + h - 1.7, title, ha='center', va='top', fontsize=8.7, fontweight='bold', color=ec)
        ax.text(x + w / 2, y + (h - 2.3) / 2, body, ha='center', va='center', fontsize=7.5, color=tcol, linespacing=1.28)

    def arrow(x1, y1, x2, y2, lbl='', col='#334155', dy=0.9):
        ax.annotate('', xy=(x2, y2), xytext=(x1, y1), arrowprops=dict(arrowstyle='->', color=col, lw=1.7))
        if lbl:
            ax.text((x1 + x2) / 2, (y1 + y2) / 2 + dy, lbl, ha='center', va='center', fontsize=7.1, fontweight='bold', color=col)

    # Background domain zones
    ax.add_patch(mpatches.FancyBboxPatch((1, 2), 18, 46.5, boxstyle='round,pad=0.4', fc='#fff7ed', ec=C_ORANGE, lw=1.3, ls='--'))
    ax.text(10, 49.8, 'Zone 1: RF & Antennas (Ep 1-4)', ha='center', fontsize=9.0, fontweight='bold', color=C_ORANGE)

    ax.add_patch(mpatches.FancyBboxPatch((21, 2), 17, 46.5, boxstyle='round,pad=0.4', fc='#fdf2f8', ec='#db2777', lw=1.3, ls='--'))
    ax.text(29.5, 49.8, 'Zone 2: AD9361 RFIC (Ep 5)', ha='center', fontsize=9.0, fontweight='bold', color='#db2777')

    ax.add_patch(mpatches.FancyBboxPatch((40, 2), 36, 46.5, boxstyle='round,pad=0.4', fc='#f0fdf4', ec=C_GREEN, lw=1.3, ls='--'))
    ax.text(58, 49.8, 'Zone 3: Zynq-7020 FPGA PL xc7z020clg400-2 (Ep 5-7)', ha='center', fontsize=9.0, fontweight='bold', color=C_GREEN)

    ax.add_patch(mpatches.FancyBboxPatch((78, 2), 21, 46.5, boxstyle='round,pad=0.4', fc='#eff6ff', ec=C_BLUE, lw=1.3, ls='--'))
    ax.text(88.5, 49.8, 'Zone 4: ARM PS7 + Host (Ep 8)', ha='center', fontsize=9.0, fontweight='bold', color=C_BLUE)

    # Zone 1 boxes
    box(2.5, 34, 15, 11.5, 'TX1 Antenna & PA', '50 Ohm Coax + Balun\nPGA-102+ PA (+15..20 dBm)\nOR Ext Linear PA (1-15 km)\nPolar CFR Protects Linearity', '#ffedd5', C_ORANGE)
    box(2.5, 19, 15, 11.5, 'RX1A + RX2A Diversity', '>= lambda/2 Spaced or\nDual-Slant +/-45 deg Sector\nOptional Masthead LNA\n(Must sit BEFORE coax!)', '#ffedd5', C_ORANGE)
    box(2.5, 4, 15, 11.5, 'VNA / SA Bench Check', 'pluto_vna_sa.py:\nS11 VSWR < 1.5:1\n30-60 dB SMA Pads Always\n(+2.5 dBm RX Max!)', '#fef9c3', '#ca8a04')

    # Zone 2 boxes
    box(22.5, 31, 14, 14.5, 'AD9361 TX Path', 'Digital HB / FIR Filters\n12-bit DAC (Top [15:4]!)\nQuad Mixer @ fc -> TX1\nZero-IF I+jQ Upconvert', '#fce7f3', '#db2777')
    box(22.5, 14, 14, 14.5, 'AD9361 2R2T RX Path', 'Shared RX_LO PLL (Phase-Sync)\nRX1A / RX2A Analog LPF\n12-bit ADC (Target -15 dBFS)\n6-pr LVDS DDR (l_clk)', '#fce7f3', '#db2777')
    box(22.5, 4, 14, 7.5, 'SPI0 + GPIO Ctrl', 'PS7 EMIO SPI0 (freq, gain)\nENABLE/TXNRX, AGC, ENSM', '#fce7f3', '#db2777')

    # Zone 3: PL split into l_clk and 100 MHz
    ax.add_patch(mpatches.FancyBboxPatch((41.5, 22), 16.5, 24.5, boxstyle='round,pad=0.2', fc='#dcfce7', ec='#15803d', lw=1.1))
    ax.text(49.75, 45.3, 'l_clk Domain (10..250 MHz)', ha='center', fontsize=7.9, fontweight='bold', color='#15803d')
    box(42.5, 35, 14.5, 9.0, 'axi_ad9361 @ 0x79020000', 'LVDS DDR Capture (DELAY=30)\nDAC_DDS_SEL=2 for PL TX\ntx_upack [15:4] -> ch0 DAC', '#ffffff', C_GREEN)
    box(42.5, 23.5, 14.5, 9.8, 'DFE + Sync (0x43C00000)', 'dfe_dc_blocker, dfe_iq_comp\ndfe_tx_cfr_ramp (0x4800)\nstf_sync + lts_corr + CORDIC', '#ffffff', C_GREEN)

    # Async FIFO CDC strip
    box(59.5, 26, 4.2, 16.5, 'CDC', 'Gray\nAsync\nFIFO\n1024\nx36\nBRAM', '#fef3c7', '#d97706')

    ax.add_patch(mpatches.FancyBboxPatch((65.0, 22), 9.8, 24.5, boxstyle='round,pad=0.2', fc='#ecfdf5', ec='#047857', lw=1.1))
    ax.text(69.9, 45.3, 'FCLK0 = 100 MHz', ha='center', fontsize=7.9, fontweight='bold', color='#047857')
    box(65.7, 34.8, 8.4, 9.2, '64-FFT & EQ', 'ofdm_fft_sdf\n1x2 MRC / Alam\nType-II SFO\n16+/-1 CP Slip', '#ffffff', '#047857')
    box(65.7, 23.5, 8.4, 9.8, 'FEC & Mailbox', 'Soft LLR + K=7\nViterbi + CRC32\n4x2KiB @0x800\n+TX Mod @0x90', '#ffffff', '#047857')

    # DMAs at bottom of Zone 3
    box(42.5, 4.5, 31.8, 14.5, 'Bypass & Raw I/Q DMA Engines (FCLK0=100M & S_AXI_HP1/2)', 'rx_dma @ 0x7C400000 (S_AXI_HP1)  |  tx_dma @ 0x7C420000 (S_AXI_HP2)\nUsed by fm-radio (2.4 MSPS), vna-sa, QPSK, and GUI C1..C4 I/Q Scope Taps!\nofdm_frame_gate muxes Passive Raw I/Q <-> Decoded FFT / X_eq / PSDU (CTRL=0x83)', '#ffffff', C_TEAL)

    # Zone 4 boxes
    box(79.5, 32.5, 18, 13.0, 'PS7 Dual Cortex-A9', 'Vendor Linux v0.38 OR\nPetaLinux plutosky_7020\niiod (:30431) / mmap 0x43C0\npluto_ofdm_rx/tx_daemon\nC-daemons -> UDP/TCP', '#dbeafe', C_BLUE)
    box(79.5, 17, 18, 13.0, 'Host Applications', 'ofdm-link: H.265 + GF(256)\n+ 7-Tab GUI (C1..C4, |H|)\nfm-radio: Wave Lock + AFC\nvna-sa: S11 Smith + S21', '#dbeafe', C_BLUE)
    box(79.5, 4, 18, 10.5, 'Build & Signoff Gates', 'Octave (12/12) -> refdec (7/7)\n-> xsim (20/20) -> Vivado WNS+\n-> tc-hw-01..07 Live HW', '#e0e7ff', C_PURPLE)

    # Inter-zone arrows
    arrow(22.5, 38.5, 17.5, 39.5, 'RF Out', C_ORANGE)
    arrow(17.5, 24.5, 22.5, 22.0, '2x RF In', C_ORANGE)
    arrow(42.5, 39.5, 36.5, 38.5, 'TX LVDS', '#db2777')
    arrow(36.5, 20.5, 42.5, 28.0, 'RX LVDS', '#db2777')
    arrow(57.0, 34.0, 59.5, 34.0, '', '#d97706')
    arrow(63.7, 34.0, 65.7, 34.0, '', '#d97706')
    arrow(74.1, 30.0, 79.5, 38.0, 'AXI-Lite\nM_AXI_GP0', C_BLUE, dy=2.2)
    arrow(74.3, 12.0, 79.5, 34.0, 'HP1/2 DDR\niiod :30431', C_TEAL, dy=-2.2)
    arrow(88.5, 32.5, 88.5, 30.0, 'GbE LAN', C_BLUE)

    ax.set_title('Figure 9.1 — Complete Zynq-7020 (xc7z020clg400-2) + AD9361 Full-Stack Engineering Architecture', fontsize=11.8, fontweight='bold', pad=8)
    _save(fig, 'ep09_zynq7020_ad9361_hw_sw_map.svg')


def main():
    gen_ep01()
    gen_ep02()
    gen_ep03()
    gen_ep04()
    gen_ep05()
    gen_ep06()
    gen_ep07()
    gen_ep08()
    gen_ep09()


if __name__ == '__main__':
    main()
