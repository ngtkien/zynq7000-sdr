# Báo cáo kỹ thuật end-to-end (chi tiết)

## Truyền video JPEG thời gian thực qua liên kết differential QPSK trên PlutoSky 7020 (GNU Radio)

| Trường | Giá trị |
|---|---|
| **Tên đề tài** | Live JPEG video over differential QPSK — hai board PlutoSky 7020 |
| **Mã công việc** | M-D1-GR (đo RF), M-D1b (MP4 / split-PC / đóng gói) |
| **Ngày báo cáo** | 2026-11-30 (cập nhật viết lại chi tiết) |
| **Trạng thái** | Hoàn thành trên bench; có số liệu lặp lại |
| **Phần cứng RF** | 2× PlutoSky 7020 — SoC Xilinx Zynq-7020 (`XC7Z020`, package **clg400**), transceiver **AD9361** |
| **Firmware board** | Vendor PlutoSDR-compatible **v0.38** (PS Linux + PL bitstream trong `BOOT.bin`) |
| **Host TX** | Linux (thực nghiệm: Arch/CachyOS + Hyprland/Wayland) · GNU Radio **3.10** · `gr-iio` · PyQt5 · ffmpeg · libiio |
| **Host RX** | macOS **hoặc** Linux · GNU Radio 3.10 · `gr-iio` · PyQt5 · libiio |
| **Octave** | Flatpak GNU Octave — mô hình **802.11a/g OFDM offline** (`projects/ofdm-link/octave/`), regression 12/12; **không** nằm trên đường RF demo video |
| **Mục tiêu đo** | Stream JPEG ~8 fps @ 640×360; đo fps, latency encode→reassembly, tỉ lệ frame CRC-ok trên RF thật @ 2.45 GHz |

### Tuyên bố phạm vi (đọc trước toàn bộ báo cáo)

1. **Đường không khí của demo video** = **differential QPSK liên tục** + giao thức **Version-1 JPEG unit** + shaping **RRC**, DSP chạy trên **host PC**. Board chỉ đóng vai trò front-end AD9361 qua **libiio**.
2. Demo **không** phải openwifi, **không** phải 802.11 MAC/PHY trên FPGA, **không** dùng IFFT/CP trên đường RF video.
3. Mục **OFDM + Octave** (mục 2, 3, 5 và một phần mục 6–7) mô tả **nền tảng dự án `ofdm-link`** và mô hình đã validate, để giải thích *vì sao* dự án hướng OFDM và *vì sao* demo ứng dụng phải xoay sang QPSK vendor trên phần cứng clg400 hiện có.
4. Mọi **số liệu RF video** ở mục 8–9 lấy từ thư mục  
   `projects/ofdm-link/results/gnuradio-live-video-2026-11-27/`  
   và báo cáo `M-D1-gnuradio-live-video.md` — không suy đoán.

---

## Mục lục

1. Tổng quan và mục tiêu  
2. Cơ sở lý thuyết OFDM  
3. OFDM trong ngữ cảnh demo / dự án  
4. Chuẩn bị thiết bị  
5. Chuẩn bị môi trường Octave (và GNU Radio)  
6. Xử lý tín hiệu số (DSP) — TX/RX chi tiết  
7. Cấu trúc script TX/RX và tham số  
8. Quy trình thử nghiệm và số liệu  
9. Kết quả và đánh giá  
10. Kết luận và tài liệu tham khảo  

---

## 1. Tổng quan và mục tiêu

### 1.1. Bài toán kỹ thuật

Cần chứng minh trên **phần cứng SDR thật** rằng có thể:

1. Lấy khung hình (frame) từ MP4 / test pattern / camera;
2. Nén JPEG dưới ngân sách bitrate của liên kết;
3. Đóng gói có **CRC** và **đồng bộ bit** (SYNC);
4. Đưa lên sóng ở ISM 2.45 GHz;
5. Thu, khôi phục bit, tái tạo JPEG và hiển thị;
6. Đo được **fps**, **latency**, **độ toàn vẹn frame**.

Đây là cổng ứng dụng tương đương mục tiêu M-D1 của dự án (video streaming), thực hiện trên đường RF khả dụng sau khi nhánh openwifi bị chặn bởi sai package FPGA.

### 1.2. Kiến trúc hệ thống tổng thể

```text
┌─────────────────────────────┐         Ethernet / libiio          ┌──────────────────────┐
│ Host TX (Linux)             │◄────── I/Q @ 2.048 Msps ──────────►│ PlutoSky TX          │
│  · ffmpeg / test / camera   │                                     │  PS: Linux v0.38     │
│  · JPEG encode + framing    │                                     │  PL: vendor FPGA     │
│  · diff QPSK + RRC (GR)     │                                     │  AD9361 → TX1        │
│  · PyQt5 status             │                                     └──────────┬───────────┘
└─────────────────────────────┘                                                │ RF 2.45 GHz
                                                                               │ diff QPSK
┌─────────────────────────────┐         Ethernet / libiio          ┌──────────▼───────────┐
│ Host RX (Mac/Linux)         │◄────── I/Q @ 2.048 Msps ──────────►│ PlutoSky RX          │
│  · PFB sync, CMA, Costas    │                                     │  PS: Linux v0.38     │
│  · diff decode → bits       │                                     │  PL: vendor FPGA     │
│  · BitDeframer/Assembler    │                                     │  RX1 → AD9361        │
│  · Qt JPEG player           │                                     └──────────────────────┘
└─────────────────────────────┘
```

**Điểm then chốt:** video **không** đi qua IP giữa hai board. Ethernet chỉ mang mẫu I/Q baseband giữa host và board của nó. Đường mang thông tin video là **RF**.

### 1.3. Phạm vi và giả định

| Trong phạm vi | Ngoài phạm vi |
|---|---|
| 2× PlutoSky 7020 clg400, vendor v0.38 | openwifi `plutosky_r2` (clg484) |
| GNU Radio differential QPSK + JPEG V1 | 802.11 CSMA/MAC trên không |
| Bench ngắn, 2.45 GHz, anten TX1/RX1 | Characterization 20–30 m / 1 km |
| Đo fps / latency / CRC frame | BER bit-level từng bit (không instrument) |
| Octave 802.11 PHY offline | OFDM trên RF của demo video này |

**Giả định vận hành**

1. `iio_info -u ip:<board>` thành công trước khi chạy flowgraph.  
2. Anten (hoặc attenuator/cáp) đúng cổng TX1/RX1.  
3. Host TX/RX có môi trường đồ họa cho Qt.  
4. IP bench ví dụ: TX `192.168.5.201`, RX `192.168.5.200` (không persistent).  
5. Tuân thủ quy định phổ tần địa phương khi phát RF.

### 1.4. Bối cảnh quyết định kiến trúc

- **2026-06:** hướng openwifi/802.11 cho D0/D1.  
- **2026-11-27:** xác định board là **clg400**, không phải R2/clg484; hybrid FIT chứng minh lỗi pinout FPGA; **xoay** D0/D1 sang GNU Radio trên firmware vendor.  
- **2026-11-27:** đóng M-D1-GR với test-pattern + metrics.  
- **2026-11-30:** M-D1b — nguồn MP4, split Linux-TX/Mac-RX, đóng gói `output/`.

Chi tiết root-cause: `reports/M-OS2-rootcause-clg400-vs-clg484.md`.

---

## 2. Cơ sở lý thuyết OFDM

> Áp dụng cho mô hình Octave `ofdm_tx` / `ofdm_rx` (IEEE 802.11a/g, 20 MHz) và đích dài hạn của dự án. **Không** mô tả điều chế trên không của demo video QPSK.

### 2.1. Nguyên lý và trực giao sóng mang

OFDM biểu diễn tín hiệu như tổng các sóng mang con điều chế độc lập:

$$
x(t)=\sum_{k\in\mathcal{K}} X_k\, e^{j 2\pi k \Delta f\, t},\qquad
\Delta f = \frac{1}{T_u}.
$$

$T_u$ là thời gian hữu ích một ký hiệu OFDM; $\Delta f$ là khoảng cách sóng mang. Trực giao trên khoảng $[0,T_u]$:

$$
\int_{0}^{T_u} e^{j 2\pi k \Delta f t}\, e^{-j 2\pi m \Delta f t}\,dt = T_u\,\delta_{km}.
$$

Thực thi số: khối tần số $\{X_k\}_{k=0}^{N-1}$ → **IFFT** kích thước $N$ → chuỗi thời gian $N$ mẫu. RX: bỏ CP → **FFT** → $\{Y_k\}$.

### 2.2. Tham số 802.11a/g trong mô hình dự án

Theo `octave/params_80211a.m`:

| Đại lượng | Ký hiệu | Giá trị |
|---|---|---|
| Sample rate | $f_s$ | 20 MHz |
| FFT size | $N$ | 64 |
| Subcarrier spacing | $\Delta f$ | $20\,\mathrm{MHz}/64 = 312.5\,\mathrm{kHz}$ |
| Cyclic prefix | $N_{CP}$ | 16 mẫu (= 0.8 µs) |
| Symbol length | $N+N_{CP}$ | 80 mẫu (= 4 µs) |
| Data subcarriers | — | 48 |
| Pilot subcarriers | — | 4 (−21, −7, +7, +21) |
| DC / guard | — | không mang dữ liệu |

Pilot polarity theo ký hiệu (chu kỳ 127 trong chuẩn; mô hình có `pilot_polarity127()`).

### 2.3. Cyclic prefix và ISI

Đáp ứng kênh đa đường $h[n]$ độ dài $L$. Nếu $L-1 \le N_{CP}$, sau khi bỏ CP, quan hệ trên mỗi sóng mang:

$$
Y_k = H_k X_k + W_k,\qquad H_k=\mathrm{DFT}\{h\}[k].
$$

Equalizer 1-tap: $\hat{X}_k = Y_k / \hat{H}_k$.

Nếu $L-1 > N_{CP}$: **ISI** giữa ký hiệu OFDM + phá hủy tuần hoàn → **ICI**.

### 2.4. Điều chế và mã kênh 802.11a/g

| Rate (Mbps) | Modulation | $N_{BPSC}$ | Coding rate |
|---:|---|---:|---:|
| 6 | BPSK | 1 | 1/2 |
| 9 | BPSK | 1 | 3/4 |
| 12 | QPSK | 2 | 1/2 |
| 18 | QPSK | 2 | 3/4 |
| 24 | 16-QAM | 4 | 1/2 |
| 36 | 16-QAM | 4 | 3/4 |
| 48 | 64-QAM | 6 | 2/3 |
| 54 | 64-QAM | 6 | 3/4 |

Mã tích chập (convolutional): generators octal **133** và **171** ($g_0,g_1$ trong `params_80211a.m`), kèm puncturing 2/3 và 3/4. Interleaver theo chuẩn; scrambler đa thức $x^7+x^4+1$ (tự đồng bộ — RX **không** giả định seed TX).

### 2.5. Cấu trúc frame thời gian (TX Octave)

```text
[ STF 160 mẫu ][ LTF 160 mẫu ][ SIGNAL 80 ][ DATA 80×N_sym ]
     │                │              │            │
  phát hiện/CFO    fine sync + H    rate+length   PSDU
```

- **STF:** chu kỳ ngắn → Schmidl–Cox detection + CFO thô.  
- **LTF:** hai bản sao 64 mẫu → fine sync (**LTS-pair**: hai đỉnh tương quan cách đúng 64 mẫu — bài học cứng của dự án), CFO tinh, ước lượng kênh.  
- **SIGNAL:** 24 bit (RATE, LENGTH, parity, tail), luôn BPSK 1/2, **không** scramble.  
- **DATA:** SERVICE(16)+PSDU+TAIL(6)+PAD → scramble → encode → interleave → map → IFFT+CP.

### 2.6. CFO và ICI

Offset tần số $\varepsilon$ (chuẩn hóa theo $\Delta f$) làm xoay pha và rò sóng mang:

$$
Y_k \approx X_k H_k\, e^{j\phi} \mathrm{sinc}(\varepsilon)
+ \sum_{m\neq k} X_m H_m\, e^{j\phi_m}\mathrm{sinc}(m-k+\varepsilon)+\cdots
$$

Mô hình RX bù CFO thô (góc autocorrelation STF) rồi CFO tinh (pha giữa hai nửa LTF).

---

## 3. Ứng dụng của OFDM trong demo / dự án này

### 3.1. Vì sao OFDM phù hợp multipath và hệ thực tế

Kênh không dây $y(t)=\sum_i a_i x(t-\tau_i)+n(t)$ chọn lọc tần số. OFDM:

- Chia thành nhiều kênh hẹp gần phẳng;
- CP chống ISI trong giới hạn delay spread;
- Pilot / LTF cho $\hat{H}_k$;
- Ghép tốt với mã kênh và thích ứng MCS.

Ứng dụng thực tế: **Wi-Fi 802.11a/g/n/ac/ax**, **LTE/5G NR (OFDMA)**, **DVB-T/T2**, **DRM**, v.v.

### 3.2. Vai trò OFDM trong repo này

| Thành phần | Vai trò |
|---|---|
| `octave/ofdm_tx.m`, `ofdm_rx.m` | Reference PHY 802.11a/g, MATLAB-compatible |
| `octave/test_regression.m` | 12/12 gates bắt buộc khi sửa PHY |
| `refdec/` | Chuỗi Python độc lập validate golden openofdm |
| `gnuradio/waveform-lab/run_ofdm_demo.py` | Thử OFDM time-scaled trên RF (nhánh lab riêng) |
| openwifi | Đích Wi-Fi đầy đủ — **blocked** trên clg400 |

### 3.3. Vì sao demo video không phát OFDM trên không

| Lý do | Chi tiết |
|---|---|
| Pinout FPGA | openwifi `plutosky_r2` = **clg484**; board thật = **clg400** |
| Thời gian đóng cổng D1 | Cần video RF **ngay** trên hardware đang có |
| Vendor path sẵn | Firmware v0.38 + demo GNU Radio QPSK/JPEG đã tồn tại và chạy được |
| Rủi ro | Flash openwifi sai pinout → AD9361 không probe |

**Tóm lại:** OFDM là **đích khoa học/kỹ thuật** của dự án; differential QPSK là **đường chứng minh ứng dụng** trên phần cứng hiện tại.

### 3.4. So sánh ngắn SC-QPSK (demo) vs OFDM (mục tiêu)

| Tiêu chí | Diff QPSK + RRC (demo) | 802.11 OFDM (mục tiêu) |
|---|---|---|
| Chống multipath dài | EQ thích nghi (CMA) trên SC | CP + EQ 1-tap / subcarrier |
| Đồng bộ | PFB clock sync + Costas | STF/LTF + CFO + pilot |
| Phổ / MAC | Liên tục, không CSMA | Burst, CSMA/CA |
| Triển khai FPGA | Không (DSP host) | Cần bitstream đúng pinout |
| Đo trong báo cáo này | Có (mục 8) | Offline Octave / golden |

---

## 4. Chuẩn bị thiết bị (device preparation)

### 4.1. Chuỗi boot vendor v0.38

```text
BootROM → (SD) BOOT.bin = FSBL + FPGA bitstream + U-Boot
        → uEnv.txt
        → uImage + devicetree.dtb + uramdisk.image.gz
        → Linux Pluto-style + IIO / AD9361
```

Năm file FAT bắt buộc (trích từ backup `mmcblk0p1`):

| File | Kích thước xấp xỉ | Nội dung |
|---|---:|---|
| `BOOT.bin` | 2.8 MB | FSBL + **FPGA** + U-Boot (`XNLX` header) |
| `uImage` | 4.4 MB | Linux kernel |
| `uramdisk.image.gz` | 6.4 MB | Rootfs ramdisk |
| `devicetree.dtb` | 22 KB | Device tree |
| `uEnv.txt` | 7.5 KB | Biến U-Boot |

**Không có `.bit` rời** trên SD vendor: bitstream nằm trong `BOOT.bin`.

QSPI factory (`mtdblock0..3`) giữ nguyên cho demo; chỉ dùng để disaster restore. Xem `docs/plutosky/firmware-and-boot.md` và gói `output/.../board/`.

### 4.2. Flash SD (khuyến nghị)

1. Format microSD FAT32.  
2. Copy đủ 5 file từ `board/vendor-firmware-v0.38/sdcard/fat-files/`.  
3. Boot switch → **SD**, nguồn điện.  
4. Serial: `root` / `analog`.  
5. Host: `iio_info -u ip:<addr>`.

Hoặc `dd` toàn partition: `mmcblk0p1.img.gz` (125 812 736 byte raw).

### 4.3. Stack phần mềm host

| Thành phần | Bắt buộc |
|---|---|
| Python 3 | Có |
| GNU Radio 3.10+ | Có (`gnuradio`, `gnuradio.digital`, `gnuradio.iio`) |
| PyQt5 | Có (GUI + JPEG Qt) |
| libiio / `iio_info` | Có |
| ffmpeg | TX khi `--source-mode file` |
| Flatpak Octave | Chỉ khi chạy mô hình `octave/` |

Kiểm nhanh:

```bash
python3 -c "from gnuradio import gr, digital, iio; import PyQt5, numpy; print('GR OK')"
iio_info -u ip:192.168.5.201 | head
command -v ffmpeg
```

### 4.4. Cấu hình RF / IIO mặc định đã chấp nhận

| Tham số | Giá trị | Ghi chú |
|---|---|---|
| Center frequency | 2.45 GHz | ISM |
| Bit rate $R_b$ | 1 024 000 bit/s | |
| Symbol rate $R_s=R_b/2$ | 512 000 sym/s | QPSK 2 bit/sym |
| SPS | 4 | |
| I/Q sample rate $f_s$ | 2 048 000 samp/s | $R_s\times\mathrm{SPS}$ |
| RRC $\alpha$ | 0.35 | excess bandwidth |
| Analog BW | $\approx R_s\times 1.2$ ≈ 614 kHz | `set_bandwidth` |
| TX attenuation | 10 dB | |
| RX gain | 35 dB | GUI slider `uhd_gain` |
| IIO TX buffer | 32 768 samples | |
| Credit | 4 096 bytes | ahead of HW |

### 4.5. Topology bench hiện tại (sau swap vai)

| Vai | Host | Board IP |
|---|---|---|
| TX | Linux PC | `ip:192.168.5.201` |
| RX | Mac (hoặc Linux) | `ip:192.168.5.200` |

Gán IP tạm (serial, `/dev/serial/by-path/` — **không** dựa `ttyUSB*` vì hai board cùng USB string):

```sh
ip addr add 192.168.5.201/24 dev eth0   # TX
ip addr add 192.168.5.200/24 dev eth0   # RX
```

### 4.6. Lỗi thường gặp và xử lý

| Triệu chứng | Nguyên nhân khả dĩ | Xử lý |
|---|---|---|
| `Unable to create context` | IP/cable/IIO | `iio_info`; `ip addr`; ping |
| Qt plugin abort (xcb/wayland) | Không có display env | Desktop terminal; export Wayland/X11 trên Linux; macOS **unset** `QT_QPA_PLATFORM` |
| RX mở nhưng đen | TX chưa chạy / sai URI / anten | RX trước; cùng 2.45 GHz; TX1/RX1 |
| `Video file not found` | Path sau `cd TX/` | Launcher absolutize hoặc path tuyệt đối |
| Underrun / CRC xấu ở 2.048 Mbit/s | Quá tải scheduler/buffer | Dùng cấu hình 1.024 Mbit/s / 8 fps / credit 4k |
| Hai reader serial cùng lúc | Xung đột USB serial | Chỉ một console / đúng `by-path` |

---

## 5. Chuẩn bị môi trường Octave và GNU Radio

### 5.1. GNU Radio — runtime bắt buộc của demo video

```bash
# RX trước
projects/ofdm-link/scripts/run-live-video-rx.sh --rx-uri ip:192.168.5.200

# TX (MP4 30 s)
projects/ofdm-link/scripts/run-live-video-tx.sh --duration 30 \
  --video-file projects/samples/sample.mp4
```

Biến môi trường hữu ích: `TX_URI`, `RX_URI`, `VIDEO_TX_DURATION`, `VIDEO_SOURCE_MODE`, `VIDEO_FILE`, `OFDM_DEMO_WS`.

### 5.2. Octave — mô hình OFDM offline

```bash
cd projects/ofdm-link/octave
flatpak run org.octave.Octave --no-gui --quiet test_regression.m
# Kỳ vọng stdout chứa: == 12/12 gates passed ==
```

Không yêu cầu package `signal` / `communications` của Octave Forge — toàn bộ tự chứa trong repo.

Các lệnh Octave tiêu biểu:

```octave
% Phát waveform 802.11a/g từ PSDU (byte 0..255)
payload = uint8('Hello OFDM');
[waveform, info] = ofdm_tx(double(payload), 12);  % 12 Mbps = QPSK 1/2
% waveform: phức, 20 Msps; info chứa metadata ký hiệu

% Thu / giải mã (có thể thêm nhiễu)
[psdu, rxinfo] = ofdm_rx(waveform);
% psdu: hàng byte; rxinfo.ok, rxinfo.cfo_total_hz, ...
```

```octave
% Kiểm multipath ngắn (test_multipath.m) — minh họa CP làm việc
w = ofdm_tx(msg, 6);
h = [1, 0, 0.3];           % giả định kênh FIR ngắn hơn CP
wn = filter(h, 1, w) + noise;
[psdu, info] = ofdm_rx(wn);
```

### 5.3. Danh mục file Octave liên quan

| File | Chức năng |
|---|---|
| `params_80211a.m` | Tham số PHY / rate table |
| `ofdm_tx.m` | TX đầy đủ STF…DATA |
| `ofdm_rx.m` | RX: SC detect, CFO, LTS-pair, EQ, Viterbi… |
| `convenc80211.m` / `viterbi80211.m` | Mã tích chập / giải mã |
| `scrambler80211.m` / `descramble80211.m` | Scrambler tự đồng bộ |
| `mapper80211.m` / `demapper80211.m` | Map/demap |
| `interleave80211.m` / `deinterleave80211.m` | Xen |
| `preamble80211.m` | STF/LTF time reference |
| `xfr_image_tx.m` / `xfr_image_rx.m` | E2E ảnh mô phỏng |
| `test_regression.m` | Cổng hồi quy 12/12 |

**Bài học cứng (AGENTS.md):**  
(1) Octave chia số nguyên **làm tròn** — luôn `double()` trước bit extract.  
(2) Loopback một mình **không** bắt bug encoder tap-reversal — cần golden ngoài.  
(3) Detect RX phải dùng **LTS-pair** (hai đỉnh cách 64), không chỉ plateau STF.

---

## 6. Xử lý tín hiệu số (DSP)

Chia hai lớp: **(A) đường demo QPSK/JPEG** — bắt buộc; **(B) đường OFDM Octave** — tham chiếu dự án.

### 6.1. Sơ đồ khối demo QPSK/JPEG (chi tiết)

```text
======= TX HOST ===========================================================
 [A] Source          MP4/ffmpeg | test pattern | QCamera
        │ RGB QImage
 [B] JPEG encode     scale → quality loop → bytes ≤ max_frame_bytes
        │
 [C] Framing         unit=CRC32||JPEG → packets 796 B (+ idle)
        │ credit paced uint8 stream
 [D] PHY TX          bytes → chunks → map → diffenc → symbols → RRC
        │ complex64 @ 2.048 Msps
        ▼
  iio.fmcomms2_sink ──Ethernet──► PlutoSky TX PL DMA → AD9361 DAC → TX1
===========================================================================
        · · · · · · · · · ·  RF 2.45 GHz  · · · · · · · · · ·
===========================================================================
  RX1 → AD9361 ADC → PL DMA ──Ethernet──► iio.fmcomms2_source
        │
 [F] PHY RX          PFB sync → CMA EQ → Costas → constellation
                     → diff_decoder → map → unpack_k_bits(2)
        │ bits 0/1
 [G] App RX          BitDeframer (8-phase SYNC) → UnitAssembler
                     → JPEG → Qt player @ ~25 ms poll
======= RX HOST ===========================================================
```

### 6.2. Tầng ứng dụng TX — JPEG và ngân sách liên kết

**Throttle:** khoảng cách encode tối thiểu $1/f_{\mathrm{fps}}$.

**Kiểm soát kích thước:** nếu $\mathrm{len}(\mathrm{JPEG})>B_{\max}$:

- giảm quality từng bước 5 (sàn ~40), hoặc  
- scale geometry $\times 0.85$;  
- nếu vẫn quá lớn ở ≤160×90 → `oversize_frames++`, **không gửi**.

**Cổng start (fail-fast):**

$$
f_{\mathrm{fps}}\cdot\left\lceil\frac{B_{\max}+4}{768}\right\rceil\cdot 796\cdot 8
\;\le\; 0.85\, R_b.
$$

Với $f_{\mathrm{fps}}=8$, $B_{\max}=10^4$, $R_b=1.024\times 10^6$: vế trái ≈ $8\times 14\times 796\times 8 = 713\,728$ bit/s $< 0.85 R_b$ → đạt.

### 6.3. Giao thức Version-1 (byte-level)

**Unit** (một frame video):

$$
\mathrm{unit}=\mathrm{CRC32_{BE}}(\mathrm{JPEG})\,\|\,\mathrm{JPEG}.
$$

**Packet** (`WIRE_SIZE=796`):

| Offset | Len | Trường | Ý nghĩa |
|---:|---:|---|---|
| 0 | 8 | SYNC | `AC DD A4 E2 F2 8C 20 FC` |
| 8 | 1 | version | = 1 |
| 9 | 1 | kind | 0=idle, 1=video part |
| 10 | 2 | size | số byte payload hợp lệ ≤768 |
| 12 | 4 | session | ID ngẫu nhiên mỗi lần start TX |
| 16 | 4 | sequence | chỉ số frame (uint32 wrap) |
| 20 | 2 | index | phần thứ $i$ |
| 22 | 2 | count | tổng số phần |
| 24 | 768 | payload | zero-pad |
| 792 | 4 | CRC32 | trên body = bytes[8:792] |

`HEADER = struct.Struct('!BBHIIHH')` ngay sau SYNC.

**Idle:** `kind=0`, payload PRNG cố định (`seed=1407`) — giữ QPSK pipe đầy khi chưa có JPEG mới.

**Queue depth 1:** frame mới đến khi blob cũ chưa phát hết → drop blob cũ (`dropped_frames`).

### 6.4. Credit pacing (đồng hồ = radio)

$$
\mathrm{credit}=C_0+\frac{N_{\mathrm{read}}(\mathrm{sink})}{S_{\mathrm{byte}}}-N_{\mathrm{written}}(\mathrm{source}),
\quad
S_{\mathrm{byte}}=4\cdot\mathrm{SPS}.
$$

(1 byte = 8 bit = 4 symbol QPSK; mỗi symbol = SPS sample → $S_{\mathrm{byte}}=16$ khi SPS=4.)

$C_0=4096$: không để phần mềm chạy quá xa trước DAC, tránh trễ buffer 64 KiB của GNU Radio/OS.

### 6.5. PHY TX — differential QPSK + RRC

Constellation chữ nhật (biên độ chuẩn hóa):

$$
\big\{ \tfrac{1+j}{\sqrt{2}},\;
\tfrac{-1+j}{\sqrt{2}},\;
\tfrac{-1-j}{\sqrt{2}},\;
\tfrac{1-j}{\sqrt{2}} \big\}
\;\leftrightarrow\; \{0,1,2,3\}.
$$

**Differential encoding:** thông tin nằm ở **chuyển tiếp** phase giữa symbol liên tiếp → RX dùng `diff_decoder_bb`, không cần absolute phase lock trùng TX.

Chuỗi nội bộ `generic_mod` (theo introspection TX):  
`bytes2chunks → symbol_mapper → diffenc → chunks2symbols → rrc_filter`.

RRC excess bandwidth $\alpha=0.35$ → chiếm phổ xấp xỉ $(1+\alpha)R_s$.

### 6.6. PHY RX — từng khối

| # | Khối | Tham số chính | Chức năng |
|---|---|---|---|
| 1 | `iio.fmcomms2_source_fc32` | 2.048 Msps, 2.45 GHz, gain 35 | Lấy I/Q |
| 2 | `pfb_clock_sync_ccf` | SPS=4, nfilts=32, loop≈$2\pi/100$, RRC α=0.35 | Timing recovery + matched filter |
| 3 | `linear_equalizer` | 15 tap, CMA µ=0.001, sps_eq=2 | Cân bằng mù/adapt |
| 4 | `costas_loop_cc` | order 4, phase_bw≈0.0628 | Carrier recovery |
| 5 | `constellation_decoder_cb` | cùng map QPSK | Hard decision |
| 6 | `diff_decoder_bb(4)` | DIFF_DIFFERENTIAL | Gỡ vi sai |
| 7 | `map_bb` + `unpack_k_bits_bb(2)` | — | Symbol → bitstream |
| 8 | `VideoReceiver` | — | Deframe ứng dụng |

Monitor Qt (constellation 4 stage, spectrum, time) **song song**, không đổi datapath.

### 6.7. BitDeframer và UnitAssembler

**BitDeframer**

1. Buffer bit 0/1.  
2. Với mỗi phase $p\in\{0..7\}$: `packbits` rồi `find(SYNC)`.  
3. Chọn vị trí SYNC sớm nhất.  
4. Đọc đúng `WIRE_SIZE*8` bit → CRC body; sai → trượt 1 bit (`bad_crc++`).  
5. Validate version/kind/size/index/count.

**UnitAssembler**

1. `kind=0` → đếm idle; có thể hết hạn partial sau 0.75 s.  
2. `sequence` mới hơn (wrap-aware `newer()`) → reset parts; cộng `lost_units` nếu bỏ khung dở.  
3. Đủ `count` phần → ghép → kiểm CRC unit → trả JPEG.  
4. Trùng index → `duplicates++`.

**Hiển thị:** poll 25 ms; `QImage.fromData(jpeg,'JPEG')`.

### 6.8. Ngân sách thời gian một frame (ví dụ)

JPEG 9000 B → unit 9004 B → $N=\lceil 9004/768\rceil=12$ packet → $12\times796=9552$ B = 76416 bit.

$$
T_{\mathrm{air}}=\frac{76416}{1.024\times 10^6}\approx 74.6\,\mathrm{ms}.
$$

Chu kỳ frame 8 fps = 125 ms → ~60% pipe cho video+framing; phần còn lại idle/margin.  
Latency đo được ~161 ms ≫ 75 ms vì gồm encode, queue/credit, RX DSP, reassembly, scheduling.

### 6.9. DSP OFDM Octave (tham chiếu — tóm tắt thuật toán RX)

Theo `ofdm_rx.m`:

1. Schmidl–Cox trên cửa sổ 16 mẫu → plateau detection.  
2. CFO thô từ góc autocorrelation STF.  
3. Cross-corr LTF; chọn **cặp đỉnh cách 64** (LTS-pair).  
4. CFO tinh từ pha giữa hai nửa LTF.  
5. $\hat{H}_k = Y_k^{\mathrm{LTF}} / L_k$ trên data+pilot.  
6. Mỗi ký hiệu: bỏ 16 CP → FFT64 → EQ → pilot derotate → 48 data tones.  
7. Demap → deinterleave → (de)puncture + Viterbi → descramble → parse SIGNAL/DATA/FCS.

---

## 7. Cấu trúc script TX/RX

### 7.1. Cây thư mục demo video

```text
projects/ofdm-link/gnuradio/live-video/
  DEMO-KIT.md
  README.md
  TX/
    r2_camera_only_tx.py              # top_block TX + argparse
    r2_camera_only_tx_epy_block_1.py  # VideoSource, protocol, Qt TX
  RX/
    r2_camera_only_rx.py              # top_block RX + GUI
    r2_camera_only_rx_epy_block_0.py  # VideoReceiver, protocol, Qt RX
  run_video_experiment.py             # harness 30 s + metrics logs
  analyze_video_metrics.py            # gộp JSONL → fps/latency
projects/ofdm-link/scripts/
  run-live-video-tx.sh | run-live-video-rx.sh | run-live-video-ws9.sh
  package-live-video-demo.sh | package-live-video-output.sh
  lib/linux-gui-env.sh
```

### 7.2. Vai trò hàm / lớp chính

| Symbol | File | Vai trò |
|---|---|---|
| `packet`, `split_unit`, `idle_packet` | epy TX/RX | Xây / hiểu wire format |
| `BitDeframer.feed` | epy | SYNC + CRC packet |
| `UnitAssembler.feed` | epy | Ghép frame + CRC unit |
| `VideoSource` | epy TX | sync_block uint8 out; encode + credit |
| `LiveQtBridge` | epy | Camera/ffmpeg/test/UI |
| `LiveVideoTx` | TX py | Nối VideoSource→mod→sink |
| `r2_camera_only_rx` | RX py | Nối source→PHY→VideoReceiver |
| `VideoReceiver.work` | epy RX | Deframe + lưu JPEG mới nhất |
| `analyze()` | analyze_video_metrics.py | Khớp (session,sequence), latency, fps |

### 7.3. Luồng dữ liệu TX→RX (logical)

```text
QImage
  → JPEG bytes
  → unit (CRC||JPEG)
  → list[packet 796 B]
  → uint8 stream (hoặc idle)
  → QPSK samples @ 2.048e6
  → IIO buffers
  → AD9361 TX
  → RF
  → AD9361 RX
  → IIO buffers
  → RX PHY → bits
  → records (kind,session,sequence,index,count,payload)
  → JPEG bytes
  → QImage / Qt pixmap
```

### 7.4. Bảng tham số CLI / biến

| Tham số | Mặc định | Vị trí |
|---|---|---|
| `--tx-uri` | `ip:192.168.5.201` | TX |
| `--rx-uri` / `RX_URI` | `ip:192.168.5.200` | RX |
| `--freq` | 2.45e9 | TX/RX |
| `--bit-rate` | 1024000 | TX (RX hardcode cùng giá trị trong file) |
| `--sps` | 4 | TX/RX |
| `--tx-attenuation` | 10.0 | TX |
| `--video-width/height` | 640 / 360 | TX |
| `--video-fps` | 8 | TX |
| `--jpeg-quality` | 65 | TX |
| `--max-frame-bytes` | 10000 | TX |
| `--iio-buffer-size` | 32768 | TX |
| `--credit-bytes` | 4096 | TX |
| `--duration` | 0 (CLI) / 30 (launcher) | TX |
| `--source-mode` | auto file/test/camera | TX |
| `--video-file` | `sample.mp4` | TX |
| `--metrics-log` / env RX metrics | optional | harness |

**Lưu ý:** RX `self.bit_rate` nằm hard-code trong `r2_camera_only_rx.py`; harness có thể patch khi quét bitrate.

### 7.5. Trích đoạn code quan trọng

**Đóng packet (TX/RX epy):**

```python
# Gói Version-1: SYNC + header + payload pad 768 + CRC32(body)
def packet(kind, session, sequence, index, count, payload):
    body = HEADER.pack(1, kind, len(payload), session, sequence, index, count)
    body += payload.ljust(PAYLOAD, b'\0')
    return SYNC + body + struct.pack('!I', zlib.crc32(body) & 0xffffffff)
```

**TX PHY connect:**

```python
self.connect((self.epy_block_1, 0), (self.digital_constellation_modulator_0, 0))
self.connect((self.digital_constellation_modulator_0, 0), (self.r2_sink, 0))
# samples_per_byte = 4 * sps  → credit so với nitems_read(sink)
```

**RX PHY (rút gọn):**

```python
# r2_source → pfb_clock_sync → linear_equalizer → costas
#   → constellation_decoder → diff_decoder → map_bb
#   → unpack_k_bits_bb(2) → epy_block_0 (VideoReceiver)
```

**Đo latency (analyze):**

```python
# Khớp theo (session, sequence); bỏ 0.5 s đuôi shutdown TX
latencies_ms = (rx[k]['mono'] - tx[k]['mono']) * 1000
fps = (len(rx_times) - 1) / (rx_times[-1] - rx_times[0])
```

**Octave TX skeleton:**

```octave
% PSDU -> 802.11a/g waveform @ 20 Msps
[waveform, info] = ofdm_tx(double(payload_bytes), mbps);
% mbps ∈ {6,9,12,18,24,36,48,54}
```

### 7.6. Hằng số bắt buộc đồng nhất TX/RX

`SYNC`, `HEADER`, `PAYLOAD=768`, `WIRE_SIZE=796`, `MAX_UNIT`, quy tắc `kind/size/index` — **copy song song** trong hai epy block; lệch một bên → mất toàn bộ video.

---

## 8. Quy trình thử nghiệm (test)

### 8.1. Tầng kiểm thử trước RF ứng dụng

| Tầng | Lệnh / cách | Pass |
|---|---|---|
| Octave PHY | `test_regression.m` | 12/12 |
| Golden openofdm | `refdec/validate_full.py` | 7/7 captures (service+fcs+rate) |
| File transfer RF | M-D0-GR | sha256 khớp |
| Video RF | mục 8.2–8.4 | fps≈8, latency~160 ms, delivery≥98% |

### 8.2. Kịch bản live-video chuẩn (đóng cổng)

1. Hai board vendor v0.38; `iio_info` OK.  
2. Cùng host (để CLOCK_MONOTONIC chung) **hoặc** split-PC cho demo vận hành.  
3. Start RX → đợi GUI.  
4. Start TX `--source-mode test` (benchmark) hoặc `file` (demo), 30 s.  
5. Thu `*-tx-metrics.jsonl`, `*-rx-metrics.jsonl`, log, frame dump mỗi 50 sequence.  
6. `analyze_video_metrics.py <run-name>`.

Định nghĩa latency:

$$
L = t_{\mathrm{rx\_complete}}^{\mathrm{(mono)}} - t_{\mathrm{tx\_encode}}^{\mathrm{(mono)}}.
$$

Bao gồm: encode JPEG, queue/credit, RF, RX DSP, reassembly. **Không** gồm độ trễ paint Qt hay exposure camera.

### 8.3. Ma trận cấu hình đã quét (30 s mỗi run)

Số liệu từ `M-D1-gnuradio-live-video.md`. `U` = số ký tự underrun trên stdout TX.

| Run | $R_b$ | fps | $B_{\max}$ | IIO buf | credit | frames hiển thị | bad CRC | lost | TX drop | U |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| base2048-buf32-credit32 | 2048000 | 10 | 19000 | 32768 | 32768 | 233 | 256 | 50 | 12 | 25 |
| buf1282048 | 2048000 | 10 | 19000 | 131072 | 32768 | 268 | 6 | 13 | 8 | 8 |
| buf1282048-rep2 | 2048000 | 10 | 19000 | 131072 | 32768 | 254 | 50 | 27 | 9 | 10 |
| buf2562048 | 2048000 | 10 | 19000 | 262144 | 32768 | 86 | 99 | 198 | 186 | 30 |
| nocredit-buf32-2048 | 2048000 | 10 | 19000 | 32768 | 0 | 270 | 22 | 11 | 6 | 12 |
| nocredit-buf128-2048 | 2048000 | 10 | 19000 | 131072 | 0 | 197 | 110 | 48 | 5 | 16 |
| bitrate1024-fps8 | 1024000 | 8 | 10000 | 32768 | 32768 | 216 | 1 | 0 | 0 | 3 |
| bitrate1024-fps8-rep2 | 1024000 | 8 | 10000 | 32768 | 32768 | 209 | 2 | 2 | 1 | 5 |
| bitrate1024-fps10-max8k | 1024000 | 10 | 8000 | 32768 | 32768 | 241 | 39 | 19 | 4 | 7 |
| bitrate1024-fps8-credit16 | 1024000 | 8 | 10000 | 32768 | 16384 | 206 | 2 | 5 | 4 | 6 |
| bitrate1024-fps8-credit8 | 1024000 | 8 | 10000 | 32768 | 8192 | 206 | 4 | 5 | 3 | 5 |
| **bitrate1024-fps8-credit4** | **1024000** | **8** | **10000** | **32768** | **4096** | **212** | **1** | **0** | **0** | **3** |
| **bitrate1024-fps8-credit4-rep2** | **1024000** | **8** | **10000** | **32768** | **4096** | **207** | **5** | **4** | **3** | **6** |

**Nhận xét ma trận**

- 2.048 Mbit/s @ 10 fps: video có, nhưng CRC/lost/underrun cao, không ổn định.  
- Buffer 262144 + credit lớn: phá credit model → drop hàng loạt.  
- 1.024 Mbit/s @ 8 fps + credit 4096: điểm vận hành lặp lại tốt nhất.

### 8.4. Kết quả đóng cổng (cấu hình chấp nhận)

#### Run 1 — `bitrate1024-fps8-credit4`

| Chỉ số | Giá trị |
|---|---|
| TX frames total | 218 |
| Evaluated (trừ tail 0.5 s) | 213 |
| RX matched CRC-ok | 213 |
| Delivery ratio | **100%** |
| RX measured fps | **7.987** |
| Latency mean / median / p95 (ms) | 161.9 / **161.4** / 175.0 |
| Latency min / max (ms) | 119.0 / 177.7 |
| JPEG mean / max (B) | 8693 / 9934 |
| Bad CRC packets / lost units | 1 / 0 |
| TX drops / oversize | 0 / 0 |

#### Run 2 — `bitrate1024-fps8-credit4-rep2`

| Chỉ số | Giá trị |
|---|---|
| Evaluated / matched | 212 / 208 |
| Delivery ratio | **98.1%** |
| Missing sequences | 37, 38, 74, 75 |
| RX fps | **7.837** |
| Latency mean / median / p95 (ms) | 163.2 / **164.5** / 173.9 |
| Latency min / max (ms) | 124.3 / 225.5 |
| Bad CRC / lost / TX drops | 5 / 4 / 3 |

#### Bằng chứng hình

- `.../bitrate1024-fps8-credit4-frames/tx-frame-0200.jpg`  
- `.../bitrate1024-fps8-credit4-frames/rx-frame-0200.jpg`  
Cùng sequence → cùng geometry test-pattern sau toàn bộ RF path.

### 8.5. Acceptance gates

| Gate | Kỳ vọng | Thực tế | Pass? |
|---|---|---|---|
| Firmware + IIO | v0.38, reachable | Như M-D0-GR | PASS |
| Video RF E2E | RX “Playing live video” | Có, frame tăng liên tục | PASS |
| fps đo được | ~8 | 7.987 / 7.837 | PASS |
| Latency đo được | encode→reassembly | median 161.4 / 164.5 ms | PASS |
| Toàn vẹn | CRC-ok cao | 100% / 98.1% | PASS |
| Visual | TX/RX khớp pattern | Frame dump khớp | PASS |

### 8.6. Kiểm thử vận hành bổ sung (M-D1b)

- Nguồn **MP4** (`projects/samples/sample.mp4`) qua ffmpeg.  
- Split: Linux TX `.201`, Mac RX `.200`, TX ≥30 s, RX first.  
- Đóng gói: `package-live-video-output.sh` → SD/BOOT/kernel/docs/host.

Không thay thế số liệu latency cùng-host ở 8.4 (hai máy khác clock).

### 8.7. Cách tái lập nhanh

```bash
# Cùng cấu hình chấp nhận (test pattern)
cd projects/ofdm-link/gnuradio/live-video/RX
PYTHONUNBUFFERED=1 python3 r2_camera_only_rx.py

cd ../TX
PYTHONUNBUFFERED=1 python3 r2_camera_only_tx.py --source-mode test \
  --bit-rate 1024000 --video-fps 8 --max-frame-bytes 10000 \
  --iio-buffer-size 32768 --credit-bytes 4096 --duration 30
```

---

## 9. Kết quả và đánh giá

### 9.1. Thành tựu

1. Liên kết video RF thật hai board trên phần cứng clg400 **không** cần openwifi.  
2. Có **metric định lượng** (fps, latency distribution, delivery, CRC).  
3. Hiểu rõ trade-off bitrate / buffer / credit qua ma trận thí nghiệm.  
4. Tách được deliverable: firmware vendor + host app + docs (`output/`).  
5. Giữ song song năng lực OFDM Octave đã validate cho hướng Wi-Fi sau này.

### 9.2. Hạn chế kỹ thuật

| Hạn chế | Hệ quả |
|---|---|
| Không OFDM/CP trên không | Kém bền multipath dài hơn Wi-Fi |
| Không MAC/ARQ/FEC ứng dụng mạnh | Mất frame khi overload (queue depth 1) |
| DSP trên host | Phụ thuộc CPU/scheduler; underrun khi bitrate cao |
| Latency ~160 ms | Chưa đủ cho điều khiển vòng kín cứng; đủ demo giám sát |
| Split-PC latency | Chưa đo chuẩn (lệch đồng hồ) |
| openwifi M-D1 gốc | Vẫn blocked đến khi có bitstream clg400 |

### 9.3. Phân tích nguồn sai số / mất frame

1. **Scheduler / IIO underrun** → lỗ hổng bit stream → CRC fail / mất SYNC phase.  
2. **Credit quá lớn hoặc buffer IIO quá lớn** → trễ + tương tác phi tuyến với pacing.  
3. **Queue depth 1** → cố ý drop frame cũ khi encode nhanh hơn pipe.  
4. **Deframer trượt bit** khi CRC sai có thể tăng `bad_crc` dù video vẫn chạy — metric quyết định là frame CRC-ok hoàn chỉnh.  
5. **JPEG size** gần trần 10 kB → nhiều packet/frame → cửa sổ mất phần rộng hơn.

### 9.4. Hướng cải tiến (ưu tiên)

1. **P0 — FPGA:** retarget openwifi (hoặc PHY OFDM riêng) đúng **clg400**.  
2. **P1 — Ứng dụng:** FEC nhẹ / ARQ / interleave frame; tăng queue có kiểm soát.  
3. **P1 — Rate adapt:** giảm fps/`B_max` khi `bad_crc` hoặc `lost_units` tăng.  
4. **P2 — Đo lường:** PTP/NTP cho latency split-PC; log EVM từ constellation sink.  
5. **P2 — Nguồn:** camera UVC thật; so sánh chất lượng chủ quan MP4 vs test pattern.  
6. **P3 — Phổ:** mask phát, đo ACLR/OBW nếu triển khai ngoài bench.

---

## 10. Kết luận và tài liệu tham khảo

### 10.1. Kết luận

Báo cáo này mô tả end-to-end demo **truyền video JPEG thời gian thực** trên hai PlutoSky 7020 bằng **differential QPSK + RRC + giao thức Version-1**, DSP trên GNU Radio host, board chạy vendor firmware **v0.38**. Với cấu hình chấp nhận $R_b=1.024\,\mathrm{Mbit/s}$, 640×360@8 fps, credit 4096 B, hệ đạt khoảng **8 fps**, latency median **~161–165 ms**, delivery frame CRC-ok **98–100%** trên hai lần đo 30 s.

Trong kiến trúc dự án `ofdm-link`, OFDM/802.11 vẫn là đích dài hạn (đã có mô hình Octave đầy đủ và bài học validation vàng); demo này là **cầu ứng dụng trung thực** trên phần cứng clg400 hiện tại, kèm gói flash/docs/host có thể tách khỏi monorepo.

### 10.2. Bản đồ “ai chạy gì” (tóm tắt một trang)

| Lớp | Thành phần cụ thể |
|---|---|
| TX host OS / app | Linux · GNU Radio · JPEG/framing/QPSK |
| RX host OS / app | macOS/Linux · GNU Radio · RX PHY/deframe/Qt |
| Board OS (PS) | Vendor Linux v0.38 (`uImage` + ramdisk) |
| FPGA (PL) | Vendor bitstream **trong** `BOOT.bin` (AD9361+DMA) |
| RF | AD9361 · 2.45 GHz · TX1/RX1 |
| Air payload | Diff QPSK mang JPEG units — **không** Wi-Fi |

### 10.3. Tài liệu tham khảo

**Nội bộ**

1. `docs/live-video-datapath.md` — datapath ngắn gọn.  
2. `docs/live-video-streaming-demo.md` — vận hành.  
3. `gnuradio/live-video/DEMO-KIT.md` — kit độc lập.  
4. `reports/M-D1-gnuradio-live-video.md` — số liệu gốc.  
5. `reports/M-D1b-live-video-mp4-split-pc.md` — MP4/split-PC.  
6. `reports/M-D0-gnuradio-file-transfer.md` — file transfer cùng RF family.  
7. `reports/M-OS2-rootcause-clg400-vs-clg484.md`, `M-OS2-hybrid-fit-clg400.md`.  
8. `docs/plutosky/firmware-and-boot.md`, `hardware.md`.  
9. `octave/params_80211a.m`, `ofdm_tx.m`, `ofdm_rx.m`.  
10. `results/gnuradio-live-video-2026-11-27/` — artifact đo.  
11. `scripts/package-live-video-output.sh` — deliverable `output/`.

**Ngoài**

12. IEEE Std 802.11 — OFDM PHY (clause 17 / 802.11a).  
13. ADI AD9361 Reference Manual; PlutoSDR / libiio documentation.  
14. GNU Radio Manual — `digital.generic_mod`, PFB clock sync, CMA, Costas.  
15. Proakis / Goldsmith — nền tảng điều chế số, equalizer, OFDM.

### 10.4. Phụ lục A — Checklist vận hành một trang

- [ ] Hai board v0.38, boot SD, `iio_info` OK  
- [ ] IP TX `.201`, RX `.200`  
- [ ] Anten TX1/RX1  
- [ ] RX host: GUI lên trước  
- [ ] TX: `--bit-rate 1024000 --video-fps 8 --credit-bytes 4096`  
- [ ] Nguồn `test` (đo) hoặc `file` (demo)  
- [ ] Sau chạy: dừng TX (ngừng phát RF)  

### 10.5. Phụ lục B — Công thức nhanh

$$
R_s=\frac{R_b}{2},\quad f_s=R_s\cdot\mathrm{SPS},\quad
S_{\mathrm{byte}}=4\cdot\mathrm{SPS},\quad
T_{\mathrm{air}}=\frac{N_{\mathrm{pkt}}\cdot 796\cdot 8}{R_b}.
$$

---

*Hết báo cáo kỹ thuật end-to-end (bản viết lại chi tiết).*
