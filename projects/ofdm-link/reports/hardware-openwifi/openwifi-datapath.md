# TX/RX datapath: image transfer over an openwifi link

Reference document — how a file actually travels end-to-end. Written after
the architecture decision to use openwifi for the link (D0/D1 applications).

## The core answer first

A file is **not** sent in one shot, and not byte-by-byte either. It is split
into chunks of roughly 1460 bytes, each traveling as an independent Wi-Fi
frame with its own full set of layer envelopes, each individually ACKed at
layer 2 within microseconds. For a 1 MB image:

```
1 MB image = 1,048,576 bytes
  → TCP splits into ~720 segments (~1460 bytes payload each)
  → each segment rides in its own Wi-Fi frame (fewer with A-MPDU aggregation)
  → each frame ACKed within 16 us (SIFS), retransmitted by hardware if lost
  → at 12 Mbps PHY: roughly 1.5 seconds end to end
```

The 1460 number is the classic deduction chain: Wi-Fi payload practical
maximum ~2304 bytes → Ethernet-style MTU 1500 → IP header 20 → TCP header
20 → **1460 bytes left for application data**. The kernel picks this size
automatically (MSS negotiation).

## Why nothing needs converting

Image files are already bytes. JPEG/PNG are byte formats — they are
transmitted exactly as stored. There is no "conversion" step anywhere in
the path; there is only cutting, wrapping, and unwrapping.

## TX datapath in detail — the journey of one segment

```mermaid
flowchart TB
    subgraph PS_TX["Board A — Linux PS (Kernel & Driver)"]
        direction LR
        P1["App: scp / nc / ffmpeg (write 64 KB)"]:::host --> P2["L4 TCP (<=1460 B segs, seq, retx, CC)"]:::ps --> P3["L3 IP (route wlan0, IP hdr)"]:::ps --> P4["L2 mac80211 (LLC/SNAP, MAC hdr, QoS, minstrel)"]:::ps --> P5["openwifi driver (DMA ring in DDR + doorbell)"]:::ps
    end

    subgraph FPGA_TX["Board A — FPGA PL (Real-Time)"]
        direction LR
        F1["L2 xpu (CSMA/CA backoff, DMA pull, exact timing)"]:::fpga --> F2["L1 ofdm_tx (20 MSPS: scramble -> conv -> interleave -> QAM -> 64-IFFT -> CP -> preamble)"]:::fpga
    end

    subgraph RF_TX["AD9361 RF Front-End"]
        direction LR
        R1["DAC -> interp/filter -> 2.4 GHz mixer -> PA -> RF"]:::rf
    end

    PS_TX --> FPGA_TX --> RF_TX

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

## What happens right after — the ACK lifecycle the app never sees

```mermaid
sequenceDiagram
    participant A_TCP as "Board A (Linux / TCP)"
    participant A_XPU as "Board A (FPGA xpu)"
    participant B as "Board B (FPGA / RF)"

    A_XPU->>B: "802.11 Data frame"
    alt Frame received cleanly
        Note right of B: "Wait 16 us (SIFS)"
        B-->>A_XPU: "ACK (len 14, d4 00)"
    else No ACK received
        A_XPU->>B: "L2 hardware retransmit (microsecond scale, invisible to Linux/TCP)"
        Note over A_TCP,A_XPU: "Only if L2 retries exhaust does Board A TCP retransmit (millisecond scale)"
        A_TCP-->>A_XPU: "L4 TCP retransmit"
    end
```

Consequence: two reliability mechanisms are stacked — L2 retransmit (microsecond scale, per-frame) and TCP retransmit (millisecond scale, per-segment).

Key insight: Wi-Fi frame loss does not directly become TCP packet loss —
L2 hides most of it. TCP only sees loss when L2 gives up after its retry
limit. That is why Wi-Fi works well with TCP, a protocol designed for
low-error wired links.

## RX datapath — mirror image

```mermaid
flowchart TB
    subgraph RF_RX["AD9361 RF"]
        direction LR
        R1["RF -> LNA -> baseband mixer -> ADC -> digital IQ"]:::rf
    end

    subgraph FPGA_RX["FPGA ofdm_rx (Real-Time Logic)"]
        direction LR
        F1["Energy detect -> STF sync -> CFO est./corr."]:::fpga --> F2["LTF ch. est. -> FFT -> EQ -> pilot derot."]:::fpga --> F3["Demap -> deinterleave -> Viterbi -> descramble -> FCS -> DMA ring"]:::fpga
    end

    subgraph PS_RX["Linux PS Stack -> App"]
        direction LR
        P1["Driver IRQ -> mac80211 (strip MAC hdr)"]:::ps --> P2["IP -> TCP (reorder, dedup, TCP ACK)"]:::ps --> P3["App read() (in-order, gapless bytes)"]:::host
    end

    RF_RX --> FPGA_RX --> PS_RX

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

## Encapsulation nesting (who wraps what)

```mermaid
flowchart LR
    E1["App: image / video (YOU)"]:::host --> E2["L4 UDP/TCP: ports, seq, ack (kernel)"]:::ps --> E3["L3 IP: src/dst, TTL, csum (kernel)"]:::ps --> E4["LLC/SNAP 8B: aa aa 03.. (kernel)"]:::ps --> E5["L2 MAC: FC, Addr1-3, QoS + FCS (driver)"]:::fpga --> E6["L1 PHY: preamble | SIGNAL | coded PSDU (FPGA)"]:::rf

    classDef host fill:#eef4ff,stroke:#4a76c9,color:#1a2b4c
    classDef ps fill:#eef9f0,stroke:#3d9950,color:#163b1e
    classDef fpga fill:#fff4e5,stroke:#d9822b,color:#4a2b09
    classDef rf fill:#fceef5,stroke:#c23b7a,color:#4a102b
```

Real captured evidence (12 Mbps QoS frame, 138 bytes, FCS-valid, M-C1b):

```
88 42          Frame Control: QoS Data
30 00          Duration (channel reservation for CSMA/CA)
e4 90 7e 15 2a 16   Address 1 (receiver)
e8 de 27 90 6e 42   Address 2 (transmitter)
e8 de 27 90 6e 40   Address 3
40 2d          Sequence Control
00 00          QoS Control
...            payload + trailing FCS (CRC32)
```

## Responsibility split with openwifi

| Layer | Implemented by | You touch it? |
|---|---|---|
| PHY (preamble, coding, modulation) | FPGA | no |
| MAC header, FCS, ACK, retransmit, CSMA/CA | driver + FPGA xpu | no |
| LLC/IP/UDP/TCP | Linux kernel | no |
| Routing, encryption (WPA2) | kernel + hostapd/wpa_supplicant | no |
| **Application data** | **you** | **only this** |

Image transfer is literally `scp photo.jpg board-b:` or one netcat pipe.
Video streaming is ffmpeg emitting UDP/RTP toward the other board's IP.

## What remains yours: application message framing

Transport framing is the stack's job, but message boundaries at the
application level are a (light) design choice:

- **TCP** is a continuous stream with no message boundaries. Sending
  multiple images over one connection needs a length prefix (4 bytes)
  or one-connection-per-image. That's a handful of lines, nothing more.
- **UDP** preserves datagram boundaries (one datagram = one message) but
  does not guarantee arrival — which for video is a feature: drop the
  frame, don't stall the stream. This is why real video runs over UDP/RTP:
  decoders tolerate a few broken macroblocks but not two seconds of stall.

## The trivial application code this enables

```python
# Complete image sender over openwifi — this is literally all of it:
import socket
s = socket.create_connection(('192.168.5.201', 5000))
with open('photo.jpg', 'rb') as f:
    while chunk := f.read(65536):
        s.sendall(chunk)   # TCP guarantees arrival, in order
```

## Aggregation and offloads — why real throughput beats naive math

- **A-MPDU aggregation** (802.11n+): many MAC frames in one PHY burst with
  a single block ACK. openwifi has basic support.
- **TCP Nagle + TSO/GRO**: small writes merged, segmentation offloaded.
- The universal networking theme: *fewer trips, fuller trucks*.

## Contrast note (software-OFDM bespoke path, for the record)

If the bespoke link is ever built, everything from mac80211 downward in
these diagrams becomes our own code — the M-C2 'IM' frame format
(magic | seq | total | len | payload | CRC16) was the miniature prototype
of exactly that layer stack. With openwifi, that entire world is already
running.
