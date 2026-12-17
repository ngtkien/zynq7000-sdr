#!/usr/bin/env python3
"""Generate crisp vector SVG architecture and datapath diagrams for FM Radio RX (projects/fm-radio/docs/).

Outputs:
  - docs/assets/fm_system_block_diagram.svg
  - docs/assets/fm_datapath_rates_and_filters.svg
"""
from __future__ import annotations

import html
from pathlib import Path

ASSETS_DIR = Path(__file__).resolve().parent / 'assets'


def _esc(text: str) -> str:
    return html.escape(text, quote=True)


def _svg_header(width: int, height: int, title: str) -> list[str]:
    return [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
        f'viewBox="0 0 {width} {height}" font-family="Inter, Segoe UI, Liberation Sans, sans-serif">',
        f'<title>{_esc(title)}</title>',
        '<defs>',
        '  <marker id="arrow" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">',
        '    <path d="M 0 1.2 L 9.5 5 L 0 8.8 z" fill="#8b949e"/>',
        '  </marker>',
        '  <marker id="arrow-blue" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">',
        '    <path d="M 0 1.2 L 9.5 5 L 0 8.8 z" fill="#58a6ff"/>',
        '  </marker>',
        '  <marker id="arrow-green" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">',
        '    <path d="M 0 1.2 L 9.5 5 L 0 8.8 z" fill="#3fb950"/>',
        '  </marker>',
        '  <marker id="arrow-orange" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">',
        '    <path d="M 0 1.2 L 9.5 5 L 0 8.8 z" fill="#f0883e"/>',
        '  </marker>',
        '  <marker id="arrow-purple" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">',
        '    <path d="M 0 1.2 L 9.5 5 L 0 8.8 z" fill="#bc8cff"/>',
        '  </marker>',
        '</defs>',
        f'<rect width="{width}" height="{height}" fill="#0d1117"/>',
    ]


def _marker_for(color: str) -> str:
    return {
        '#58a6ff': 'arrow-blue',
        '#3fb950': 'arrow-green',
        '#f0883e': 'arrow-orange',
        '#bc8cff': 'arrow-purple',
    }.get(color, 'arrow')


def _container(
    x: float,
    y: float,
    w: float,
    h: float,
    title: str,
    fill: str,
    stroke: str,
    header_fill: str,
    title_color: str,
    header_x: float | None = None,
    header_w: float | None = None,
    header_h: float = 28,
) -> str:
    """Draw a dashed layer container with a top header bar and NO centered duplicate text."""
    hx = x if header_x is None else header_x
    hw = w if header_w is None else header_w
    parts = [
        f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="8" fill="{fill}" stroke="{stroke}" stroke-width="1.5" stroke-dasharray="6,4"/>',
        f'<rect x="{hx}" y="{y}" width="{hw}" height="{header_h}" rx="8" fill="{header_fill}" stroke="{stroke}" stroke-width="1.4"/>',
        f'<text x="{hx + hw / 2.0}" y="{y + header_h / 2.0 + 4.5}" text-anchor="middle" font-size="12" font-weight="700" fill="{title_color}">{_esc(title)}</text>',
    ]
    return '\n'.join(parts)


def _box(
    x: float,
    y: float,
    w: float,
    h: float,
    title: str,
    lines: list[str] | None = None,
    fill: str = '#161b22',
    stroke: str = '#30363d',
    title_color: str = '#f0f6fc',
    body_color: str = '#9da7b3',
    rx: int = 8,
    dashed: bool = False,
    title_size: int = 13,
    body_size: int = 11,
) -> str:
    dash = ' stroke-dasharray="6,4"' if dashed else ''
    parts = [
        f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{rx}" fill="{fill}" stroke="{stroke}" stroke-width="1.6"{dash}/>'
    ]
    cx = x + w / 2.0
    if lines:
        ty = y + 22
        parts.append(
            f'<text x="{cx}" y="{ty}" text-anchor="middle" font-size="{title_size}" font-weight="700" fill="{title_color}">{_esc(title)}</text>'
        )
        for idx, line in enumerate(lines):
            ly = ty + 18 + idx * 15.5
            parts.append(
                f'<text x="{cx}" y="{ly}" text-anchor="middle" font-size="{body_size}" fill="{body_color}">{_esc(line)}</text>'
            )
    else:
        parts.append(
            f'<text x="{cx}" y="{y + h / 2.0 + 4}" text-anchor="middle" font-size="{title_size}" font-weight="700" fill="{title_color}">{_esc(title)}</text>'
        )
    return '\n'.join(parts)


def _arrow(x1: float, y1: float, x2: float, y2: float, color: str = '#8b949e', label: str = '', dx: float = 0, dy: float = -7) -> str:
    m = _marker_for(color)
    out = [f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke="{color}" stroke-width="1.8" marker-end="url(#{m})"/>']
    if label:
        mx = (x1 + x2) / 2.0 + dx
        my = (y1 + y2) / 2.0 + dy
        out.append(
            f'<text x="{mx}" y="{my}" text-anchor="middle" font-size="10.5" font-weight="600" fill="{color}">{_esc(label)}</text>'
        )
    return '\n'.join(out)


def build_system_block_diagram() -> str:
    W, H = 1360, 720
    el = _svg_header(W, H, 'PlutoSky FM Radio Receiver System Architecture (RX-Only)')

    el.append('<text x="680" y="34" text-anchor="middle" font-size="19" font-weight="700" fill="#f0f6fc">'
              'PlutoSky 7020 / ZedBoard FM Radio Receiver (RX/fm_rx.py) — System Architecture</text>')
    el.append('<text x="680" y="55" text-anchor="middle" font-size="12" fill="#8b949e">'
              'RX-Only Broadcast WBFM &amp; NBFM Reception over Gigabit Ethernet libiio (:30431) with Real-Time DSP &amp; Audio Sinks</text>')

    # Layer 1: RF Antenna + SDR Hardware (y=74..242)
    el.append(_container(
        30, 74, 1300, 168,
        'RF FRONT-END & SDR HARDWARE  (PlutoSky 7020 / ZedBoard + AD-FMCOMMS2/3 — RX1 Path)',
        fill='#15141e', stroke='#bc8cff', header_fill='#211b33', title_color='#d2a8ff',
    ))

    el.append(_box(50, 114, 240, 112, 'Broadcast / NBFM Antenna', [
        '70 MHz - 6 GHz RF Capture',
        '87.5 - 108.0 MHz FM Band',
        'Max RX1 Safe Input: +2.5 dBm',
        '(Use >= 30 dB atten on bench)',
    ], fill='#21181c', stroke='#f0883e', title_color='#ffb86c'))

    el.append(_box(350, 114, 280, 112, 'AD9361 RX1 Zero-IF Front-End', [
        'f_LO = f_target - 250 kHz (Low-IF)',
        '2.4 MSPS Baseband (12-bit ADC)',
        '1.8 MHz Analog RF Bandwidth',
        'Manual (-3..73 dB) or slow_attack',
    ], stroke='#f0883e'))

    el.append(_box(690, 114, 280, 112, 'Zynq-7020 PL (Bypass Mode)', [
        'axi_ad9361 @ 0x79020000',
        'user_slot_0 @ 0x43C00000 (0x83)',
        '--ensure-pl-bypass over SSH',
        'Bit-exact 2.4 MSPS IQ -> DMA',
    ], stroke='#bc8cff'))

    el.append(_box(1030, 114, 280, 112, 'Zynq-7020 PS7 + iiod', [
        'Vendor Linux v0.38 / Kuiper',
        'axi_ad9361_adc_dma @ 0x7C400000',
        '4x 48,000-sample kernel bufs',
        'Gigabit Ethernet iiod TCP :30431',
    ], stroke='#bc8cff'))

    el.append(_arrow(290, 170, 348, 170, '#f0883e', 'RF In', dy=-8))
    el.append(_arrow(630, 170, 688, 170, '#bc8cff', 'LVDS DDR', dy=-8))
    el.append(_arrow(970, 170, 1028, 170, '#bc8cff', 'AXI HP1', dy=-8))

    # Inter-layer Gigabit Ethernet corridor (y=242..312): completely unobstructed!
    # Layer 2 header sits on the right (x=320..1330) so the orthogonal drop at x=170 passes through clear space!
    el.append(_container(
        30, 312, 1300, 276,
        'HOST RX WORKSTATION  (RX/fm_rx.py + fm_radio_common.py + fm_radio_ui.py)',
        fill='#111a16', stroke='#2ea043', header_fill='#13261b', title_color='#7ee787',
        header_x=320, header_w=1010,
    ))

    # Orthogonal staircase arrow from PS7+iiod bottom (1170, 226) -> corridor y=276 -> drop at x=170 to PlutoFmRxDevice top (170, 352)
    el.append('<path d="M 1170 226 L 1170 276 L 170 276 L 170 350" '
              'fill="none" stroke="#3fb950" stroke-width="2.0" marker-end="url(#arrow-green)"/>')
    el.append('<rect x="465" y="264" width="410" height="22" rx="6" fill="#0d1117" stroke="#2ea043" stroke-width="1.0"/>')
    el.append('<text x="670" y="279" text-anchor="middle" font-size="11" font-weight="700" fill="#7ee787">'
              'Gigabit Ethernet TCP :30431  (2.4 MSPS int16 IQ, 48,000 samples / 20 ms)</text>')

    el.append(_box(50, 354, 240, 122, 'PlutoFmRxDevice (libiio)', [
        'ctypes libiio TCP client',
        '48,000-sample block (20 ms)',
        'int16 / 2048.0 -> complex64',
        'RSSI & hw_gain_db poller',
    ], stroke='#3fb950'))

    el.append(_box(335, 354, 325, 122, 'FmDemodulator & FmBandScanner', [
        '20th-Pct Wideband Noise Est (+/-750 kHz)',
        'Pre-Filter Digital Fine AFC + 5x/10x FIR',
        'Polar Discrim + Click Blanker + Wave Lock',
        '19/38 kHz Stereo MPX + Hi-Blend + De-emph',
    ], stroke='#3fb950'))

    el.append(_box(705, 354, 290, 122, 'AudioDspChain & SINAD', [
        '480-pt sqrt-Hann STFT Wiener NR',
        'Voice / Warm / Flat RBJ Biquad EQ',
        'Squelch-gated RMS AGC + tanh Limiter',
        '12,000-pt 1 kHz SINAD / SNR / THD',
    ], stroke='#3fb950'))

    el.append(_box(1040, 354, 270, 122, 'Non-Blocking Sinks & Qt UI', [
        'LocalAudioPlayer (deque maxlen=12)',
        'pw-play --raw / paplay / aplay (48k)',
        'UDP Audio :9950 (raw / fmau) + WAV',
        'UDP Telemetry JSON :9952 + Qt5 GUI',
    ], stroke='#58a6ff'))

    el.append(_arrow(290, 415, 333, 415, '#3fb950', 'IQ', dy=-8))
    el.append(_arrow(660, 415, 703, 415, '#3fb950', 'PCM', dy=-8))
    el.append(_arrow(995, 415, 1038, 415, '#58a6ff', 'Out', dy=-8))

    el.append(_box(50, 496, 1260, 74, 'Offline Calibrated Receiver Verification Modes (No RF Hardware Needed)', [
        '--simulate-dbm <INPUT_DBM>  : SimulatedFmChannel (kTB = -174 dBm/Hz, NF = 4 dB, Zero-IF DC spike, 12-bit ADC quantization)',
        '--simulate-band --scan      : MultiStationSimSource (91.0 / 99.9 / 104.5 MHz modulated FM stations + 100.0 MHz CW/SPUR rejection)',
    ], fill='#161b22', stroke='#30363d'))

    # Bottom banner (y=606..696)
    el.append(_box(30, 606, 1300, 90, 'Receiver Engineering Contracts & Calibration Notes', [
        '1. Integer Rate Chain: 2.4 MSPS (AD9361 >= 2.083334 MSPS min) -> 5x FIR -> 480 kSPS (IF / MPX) -> 10x -> 48 kSPS (Audio); 1 block = 20 ms.',
        '2. Low-IF (+250 kHz) + Order-Statistic Noise: Tunes f_LO = f_c - 250 kHz so 0 Hz LO DC stays out of the IF band; 20th-pct noise ignores +/-200 kHz neighbors.',
        '3. Decoupled Audio Sink: LocalAudioSink drains a bounded deque(maxlen=12) on a dedicated thread so speaker backpressure never stalls AD9361 IIO reads.',
    ], fill='#161b22', stroke='#30363d', title_color='#f0f6fc', body_color='#c9d1d9'))

    el.append('</svg>')
    return '\n'.join(el)


def build_datapath_rates_and_filters() -> str:
    W, H = 1380, 790
    el = _svg_header(W, H, 'FM Radio RX Multi-Rate DSP Datapath and Frequency Plan')

    el.append('<text x="690" y="34" text-anchor="middle" font-size="19" font-weight="700" fill="#f0f6fc">'
              'FM Radio Receiver Multi-Rate DSP Datapath &amp; Frequency Plan (20 ms = 48,000 / 9,600 / 960 Samples)</text>')

    # RX Datapath Row 1 (y=90..192)
    el.append('<text x="35" y="72" font-size="14" font-weight="700" fill="#7ee787">A. FRONT-END, IF FILTERING, AFC &amp; FM DISCRIMINATOR (2.4 MSPS -&gt; 480 kSPS / 48 kSPS)</text>')
    rx_row1 = [
        (35, 90, 195, 102, 'S1a. Wideband Noise', ['4096-pt Hann FFT', '|f| <= 750 kHz, |f| > 12k', 'Exclude |f-fc| <= 125k', 'Q20 / 0.22314 -> ENBW']),
        (260, 90, 210, 102, 'S1b. Low-IF + Fine AFC', ['Mix -(250k + afc_hz)', '75-tap FIR @ 215 kHz', 'Decim 5x -> 480 kSPS']),
        (500, 90, 210, 102, 'S2. IF Channel Filter', ['WBFM @480k: 65-tap FIR', 'NBFM: 91-tap 10x -> 48k', '+ 65-tap 6.25 kHz FIR']),
        (740, 90, 215, 102, 'S3a. Polar Discriminator', ['angle(z[n] * conj(z[n-1]))', 'mpx = (f_inst - cfo)/f_dev', 'Blanker: clip |mpx|>1.30']),
        (985, 90, 200, 102, 'S2b. Wave Lock & AFC', ['C/N + Quieting (68-96k)', '+ Env Coherence + Mod', 'AFC += 0.45 * block_cfo']),
        (1215, 90, 130, 102, 'S3b. Squelch', ['C/N >= thresh', '1.5 dB hyst', '5 ms ramp']),
    ]
    for x, y, w, h, t, ls in rx_row1:
        el.append(_box(x, y, w, h, t, ls, stroke='#2ea043'))
    el.append(_arrow(230, 141, 258, 141, '#3fb950'))
    el.append(_arrow(470, 141, 498, 141, '#3fb950'))
    el.append(_arrow(710, 141, 738, 141, '#3fb950'))
    el.append(_arrow(955, 141, 983, 141, '#3fb950'))
    el.append(_arrow(1185, 141, 1213, 141, '#f0883e'))

    # Dedicated clean routing lanes between Row 1 (y=192) and Section B header (y=290):
    # Track 1 (y=214): Orange dashed AFC loop feedback (x=1085 -> x=365)
    el.append('<path d="M 1085 192 L 1085 214 L 365 214 L 365 194" '
              'fill="none" stroke="#f0883e" stroke-width="1.5" stroke-dasharray="5,3" marker-end="url(#arrow-orange)"/>')
    el.append('<text x="725" y="230" text-anchor="middle" font-size="10.5" font-weight="600" fill="#f0883e">'
              'Pre-filter AFC Loop Feedback (clamped +/-75 kHz WBFM, +/-6 kHz NBFM)</text>')

    # Track 2 (y=246): Green MPX signal feed from S3a bottom (847, 192) -> S3c top (145, 314)
    el.append('<path d="M 847 192 L 847 246 L 145 246 L 145 312" '
              'fill="none" stroke="#3fb950" stroke-width="1.7" marker-end="url(#arrow-green)"/>')
    el.append('<rect x="330" y="236" width="230" height="17" rx="4" fill="#0d1117"/>')
    el.append('<text x="445" y="248" text-anchor="middle" font-size="10" font-weight="600" fill="#7ee787">'
              'MPX Baseband @ 480 kSPS (WBFM)</text>')

    # Track 3 (y=266): Orange dashed Squelch ramp from S3b bottom (1280, 192) -> S3e top-right (735, 312)
    el.append('<path d="M 1280 192 L 1280 266 L 735 266 L 735 312" '
              'fill="none" stroke="#f0883e" stroke-width="1.4" stroke-dasharray="4,3" marker-end="url(#arrow-orange)"/>')
    el.append('<rect x="920" y="256" width="165" height="17" rx="4" fill="#0d1117"/>')
    el.append('<text x="1002" y="268" text-anchor="middle" font-size="10" font-weight="600" fill="#f0883e">'
              '5 ms Squelch Gate Ramp</text>')

    # RX Datapath Row 2 (y=314..420) — Section B title cleanly fits x=170..680 between vertical drops at x=145 and x=735
    el.append('<text x="170" y="296" font-size="13.5" font-weight="700" fill="#79c0ff">B. STEREO MPX, DE-EMPHASIS, VOICE DSP &amp; SINAD (480 -&gt; 48 kSPS)</text>')
    rx_row2 = [
        (35, 314, 220, 106, 'S3c. L+R & 19k Pilot', ['8th-ord Elliptic 15.2 kHz', '>=68 dB stop @ 20 kHz', '19k PLL: 2nd 150 Hz LPF']),
        (285, 314, 230, 106, 'S3d. Coherent 38k & Blend', ['c38 = 2*Re((e^jw19 * p_unit)^2)', 'Auto Hi-Blend: 18..32 dB C/N', 'Decim 10x -> L, R @ 48 kHz']),
        (545, 314, 210, 106, 'S3e. Notch & De-Emph', ['19 kHz IIR Notch (Q=25)', 'Matched 50/75 us SOS', 'Squelch envelope ramp']),
        (785, 314, 220, 106, 'S4a. STFT Wiener NR', ['480-pt sqrt-Hann (50% OL)', 'Min-stat noise + DD SNR', 'Gain floor 0.15 (-16.5 dB)']),
        (1035, 314, 190, 106, 'S4b. EQ + AGC + Limiter', ['Voice / Warm / Flat SOS', 'RMS AGC target 0.25', 'tanh soft limiter']),
        (1245, 314, 100, 106, 'S4c. Sinks', ['12k SINAD', 'pw-play', 'UDP / WAV']),
    ]
    for x, y, w, h, t, ls in rx_row2:
        el.append(_box(x, y, w, h, t, ls, stroke='#388bfd'))
    for idx in range(len(rx_row2) - 1):
        x1 = rx_row2[idx][0] + rx_row2[idx][2]
        x2 = rx_row2[idx + 1][0] - 2
        el.append(_arrow(x1, 367, x2, 367, '#58a6ff'))

    # Frequency Plan & MPX Spectrum Diagrams (bottom half: y=468..768)
    el.append('<text x="35" y="452" font-size="14" font-weight="700" fill="#d2a8ff">C. RF LOW-IF SPECTRUM PLAN (2.4 MSPS Baseband) &amp; RECEIVED MPX SPECTRUM (480 kSPS)</text>')

    # Left: RF Low-IF spectrum plan (container with top title header!)
    el.append(_container(
        35, 468, 635, 298,
        'AD9361 Complex Baseband Spectrum (2.4 MSPS: -1.2 MHz to +1.2 MHz)',
        fill='#12161f', stroke='#30363d', header_fill='#18202c', title_color='#f0f6fc',
    ))
    el.append('<line x1="65" y1="670" x2="640" y2="670" stroke="#8b949e" stroke-width="1.5"/>')
    el.append('<rect x="115" y="646" width="475" height="24" fill="#1f2937" opacity="0.85"/>')
    el.append('<line x1="352" y1="670" x2="352" y2="554" stroke="#f85149" stroke-width="2.5"/>')
    el.append('<text x="330" y="544" text-anchor="end" font-size="10.5" font-weight="700" fill="#ffa198">0 Hz LO DC Spike</text>')
    el.append('<text x="352" y="688" text-anchor="middle" font-size="10" fill="#9da7b3">0 (f_LO)</text>')
    el.append('<path d="M 386 670 Q 412 544 438 670 Z" fill="#2ea043" fill-opacity="0.35" stroke="#3fb950" stroke-width="2"/>')
    el.append('<text x="435" y="528" text-anchor="middle" font-size="10.5" font-weight="700" fill="#7ee787">Target FM (+250 kHz)</text>')
    el.append('<text x="412" y="688" text-anchor="middle" font-size="10" fill="#7ee787">+250k</text>')
    el.append('<path d="M 442 670 Q 460 578 478 670 Z" fill="#d29922" fill-opacity="0.30" stroke="#d29922" stroke-width="1.5"/>')
    el.append('<text x="525" y="566" text-anchor="middle" font-size="10" fill="#e3b341">Adjacent (+/-200k)</text>')
    el.append('<line x1="170" y1="712" x2="535" y2="712" stroke="#58a6ff" stroke-width="1.5" marker-start="url(#arrow-blue)" marker-end="url(#arrow-blue)"/>')
    el.append('<text x="352" y="732" text-anchor="middle" font-size="10.5" fill="#79c0ff">20th-Pct Noise Estimator Span (+/-750 kHz, excludes |f|&lt;12k &amp; |f-250k|&lt;125k)</text>')
    el.append('<text x="115" y="688" text-anchor="middle" font-size="10" fill="#9da7b3">-750k</text>')
    el.append('<text x="590" y="688" text-anchor="middle" font-size="10" fill="#9da7b3">+750k</text>')

    # Right: MPX baseband spectrum (container with top title header!)
    el.append(_container(
        695, 468, 650, 298,
        'Post-Discriminator WBFM MPX Spectrum (480 kSPS: 0 to 100 kHz)',
        fill='#12161f', stroke='#30363d', header_fill='#18202c', title_color='#f0f6fc',
    ))
    el.append('<line x1="725" y1="670" x2="1315" y2="670" stroke="#8b949e" stroke-width="1.5"/>')
    el.append('<rect x="728" y="582" width="90" height="88" fill="#388bfd" fill-opacity="0.30" stroke="#58a6ff" stroke-width="1.6"/>')
    el.append('<text x="773" y="572" text-anchor="middle" font-size="10.5" font-weight="700" fill="#79c0ff">L+R (0-15k)</text>')
    el.append('<line x1="842" y1="670" x2="842" y2="546" stroke="#f0883e" stroke-width="2.5"/>')
    el.append('<text x="842" y="536" text-anchor="middle" font-size="10.5" font-weight="700" fill="#f0883e">19k Pilot (9%)</text>')
    el.append('<rect x="865" y="592" width="165" height="78" fill="#2ea043" fill-opacity="0.28" stroke="#3fb950" stroke-width="1.6"/>')
    el.append('<line x1="947" y1="670" x2="947" y2="574" stroke="#7ee787" stroke-width="1.2" stroke-dasharray="3,3"/>')
    el.append('<text x="947" y="566" text-anchor="middle" font-size="10.5" font-weight="700" fill="#7ee787">L-R DSB-SC (38 kHz +/-15k)</text>')
    el.append('<rect x="1105" y="618" width="170" height="52" fill="#bc8cff" fill-opacity="0.22" stroke="#bc8cff" stroke-width="1.5" stroke-dasharray="5,3"/>')
    el.append('<text x="1190" y="608" text-anchor="middle" font-size="10.5" font-weight="700" fill="#d2a8ff">Ultrasonic Quieting Band</text>')
    el.append('<text x="1190" y="648" text-anchor="middle" font-size="10" fill="#d2a8ff">68..96 kHz (Wave Lock)</text>')
    for f_khz, px in ((0, 728), (15, 818), (19, 842), (38, 947), (53, 1030), (68, 1105), (96, 1275)):
        el.append(f'<text x="{px}" y="688" text-anchor="middle" font-size="10" fill="#9da7b3">{f_khz}k</text>')
    el.append('<text x="1020" y="732" text-anchor="middle" font-size="10.5" fill="#9da7b3">'
              'Elliptic 8th-order LPF cuts at 15.2 kHz (-59.9 dB @ 19k, -70.0 dB @ 23k) before 10x decimation to 48 kSPS</text>')

    el.append('</svg>')
    return '\n'.join(el)


def main() -> int:
    ASSETS_DIR.mkdir(parents=True, exist_ok=True)
    p1 = ASSETS_DIR / 'fm_system_block_diagram.svg'
    p2 = ASSETS_DIR / 'fm_datapath_rates_and_filters.svg'
    p1.write_text(build_system_block_diagram() + '\n')
    p2.write_text(build_datapath_rates_and_filters() + '\n')
    print(f'Wrote {p1} ({p1.stat().st_size} bytes)')
    print(f'Wrote {p2} ({p2.stat().st_size} bytes)')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
