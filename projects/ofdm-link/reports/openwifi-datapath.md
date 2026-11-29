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

```
 BOARD A (PlutoSky)
 ==================================================================

 [app: scp / nc / ffmpeg]
      |  write(buf, 64KB)      <- app writes freely; kernel does the rest
      v
 +-------------------------------------------------------------------+
 | TCP layer (kernel)                                                |
 |  * cuts the stream into <=1460-byte segments                      |
 |  * assigns a sequence number to EVERY BYTE                        |  L4
 |  * keeps a copy in the retransmit buffer                          |
 |  * congestion control paces the sending rate                      |
 +-------------------------------------------------------------------+
      |  skb (socket buffer)
      v
 +-------------------------------------------------------------------+
 | IP layer (kernel)                                                 |
 |  * routing lookup: which interface? -> wlan0                      |  L3
 |  * adds IP header: src/dst IP, TTL                                |
 +-------------------------------------------------------------------+
      |
      v
 +-------------------------------------------------------------------+
 | mac80211 (kernel)                                                 |
 |  * adds LLC/SNAP + 802.11 MAC header                              |
 |  * sequence number, QoS queues (4 priority levels)                |  L2 (soft)
 |  * rate selection (minstrel: adapts 6..54 Mbps to the channel)    |
 +-------------------------------------------------------------------+
      |  complete frame (minus FCS)
      v
 +-------------------------------------------------------------------+
 | openwifi driver (kernel module)                                   |
 |  * queues frame into a DMA ring buffer in DDR                     |
 |  * writes doorbell -> FPGA knows there is work                    |
 +-------------------------------------------------------------------+
      |  descriptor ring — CPU copies nothing per sample
      v
 +===================================================================+
 | FPGA — this is where real-time begins                             |
 |                                                                   |
 |  xpu (microsecond MAC):                                           |
 |   1. CSMA/CA: is the channel free? random backoff                 |  L2 (hard)
 |   2. when due, pulls the frame from DDR by DMA                    |
 |   3. feeds ofdm_tx with exact timing                              |
 |                                                                   |
 |  ofdm_tx core (per frame, real-time 20 MSPS):                     |
 |   scramble -> convolutional encode -> interleave                  |  L1
 |   -> map symbols -> 64-IFFT -> add CP -> prepend preamble         |
 +===================================================================+
      |  digital IQ samples @ 20-61 MSPS
      v
 +-------------------------------------------------------------------+
 | AD9361                                                            |
 |  DAC -> interpolation/filter -> mixer up to 2.4 GHz -> PA         |
 +-------------------------------------------------------------------+
      |
      v ~~~ RF ~~~
```

## What happens right after — the ACK lifecycle the app never sees

```
Board B receives frame  --16 us (SIFS)-->  fires the len-14 ACK frame
                                           (the 'd4 00' frame decoded in M-C1b!)
                                           |
Board A sees no ACK   ----------------->   xpu retransmits BY ITSELF
                                           |      (a few attempts)
                                           |      entirely inside FPGA/driver;
                                           |      Linux and TCP never know
                                           v
Consequence: TWO reliability mechanisms are stacked:
  L2 retransmit (microsecond scale, per-frame)
  + TCP retransmit (millisecond scale, per-segment)
```

Key insight: Wi-Fi frame loss does not directly become TCP packet loss —
L2 hides most of it. TCP only sees loss when L2 gives up after its retry
limit. That is why Wi-Fi works well with TCP, a protocol designed for
low-error wired links.

## RX datapath — mirror image

```
 ~~~ RF ~~~
 AD9361: LNA -> mixer down to baseband -> ADC -> digital IQ
      v
 FPGA ofdm_rx (exactly what was validated in octave in M-C1a..M-C1c,
 but hardened into real-time logic):
   energy detect -> STF autocorrelation sync -> CFO estimate + correct
   -> LTF channel estimate -> per-symbol FFT -> equalize
   -> pilot derotation -> demap -> deinterleave -> Viterbi -> descramble
   -> FCS check -> clean frame into the DMA ring
      ^ every block validated in M-C1 lives exactly here, in hardware
      v
 driver interrupt -> mac80211 strips MAC header -> IP -> TCP:
   * orders segments by sequence number (they can arrive out of order!)
   * fills gaps, drops duplicates
   * sends TCP ACKs back upstream (each itself a Wi-Fi frame!)
      v
 app read() -> bytes come out IN ORDER, GAPLESS -> written to file
```

## Encapsulation nesting (who wraps what)

```
+- LAYER 1 PHY:  preamble | SIGNAL | [coded PSDU]              <- FPGA
|  +- LAYER 2 MAC:  FC Dur Addr1-3 Seq QoS | [payload] | FCS   <- driver
|  |  +- LLC/SNAP (8 bytes): aa aa 03 00 00 00 + EtherType     <- kernel
|  |  |  +- LAYER 3 IP: src/dst IP, TTL, checksum | [payload]  <- kernel
|  |  |  |  +- LAYER 4 UDP/TCP: ports, seq, ack | [payload]    <- kernel
|  |  |  |  |  +- APPLICATION: image bytes / video stream      <- YOU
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
