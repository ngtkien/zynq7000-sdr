/*
 * sa_daemon - PlutoSky 7020 spectrum frame server for the sa_fft PL profile.
 *
 * Maps the 128 KiB sa_fft AXI window at 0x43C00000 through /dev/mem, programs
 * the DDC/FFT control registers, and streams the committed spectrum bank to UDP
 * subscribers as host-readable frames:
 *
 *   16 x u32 little-endian header + N int16 little-endian bins (0.01 dBFS)
 *
 * The header layout matches pack_pl_frame()/parse_pl_frame() in the vna-sa host,
 * including the zlib-compatible CRC32 over the bin payload.
 *
 * Commands (UDP, text):
 *   "SAFFSUB"                          subscribe the sender to frames
 *   "SAFFSTOP"                         unsubscribe
 *   "SAFFCFG <center_hz> <span_hz> <decim_log2> <fs_in_hz>"
 *                                      update DDC/FFT configuration
 *
 * Build (cross): arm-linux-gnueabihf-gcc -O2 -o sa_daemon sa_daemon.c
 * Run  (board): ./sa_daemon --fs-in 61440000 --decim 6 --fps 30 --center 2450000000
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define SA_AXI_BASE        0x43C00000UL
#define SA_AXI_SIZE        0x00020000UL   /* 128 KiB */
#define SA_BUF_BASE        0x00010000UL
#define SA_BUF_BANK_STRIDE 0x00008000UL

#define SA_REG_CTRL        0x008
#define SA_REG_STATUS      0x00C
#define SA_REG_NCO_FTW     0x010
#define SA_REG_DECIM       0x014
#define SA_REG_FFT_CFG     0x018
#define SA_REG_TRIG_CFG    0x01C
#define SA_REG_FS_DEC      0x020
#define SA_REG_RBW         0x024
#define SA_REG_SPAN        0x028
#define SA_REG_PEAK_LEVEL  0x02C
#define SA_REG_PEAK_BIN    0x030
#define SA_REG_SEQ         0x034
#define SA_REG_DROPS       0x038
#define SA_REG_BANK        0x03C
#define SA_REG_CENTER_LO   0x040
#define SA_REG_CENTER_HI   0x044
#define SA_REG_DETECTOR    0x04C
#define SA_REG_TRIG_TS     0x050
#define SA_REG_TRACE       0x054
#define SA_REG_ZSPAN       0x058

#define SA_MAGIC           0x44464531u
#define SA_VERSION         0x0001000Au
#define SA_FRAME_MAGIC     0x53414646u

#define SA_N_FFT           4096
#define SA_MAX_SUBS        8
#define SA_UDP_PORT_DEF    9902

static volatile uint32_t *g_reg;
static unsigned char *g_buf;
static int g_nfft = SA_N_FFT;
static uint64_t g_fs_dec;
static uint64_t g_fs_in = 61440000ULL;
static uint32_t g_decim_log2 = 6;
static uint64_t g_center_hz = 1000000000ULL;
static uint32_t g_span_hz = 2400000;
static uint32_t g_detector;
static int g_force;
static int g_hold;
static uint32_t g_log2n = 12;
static uint32_t g_trig_cfg;
static uint64_t g_hclr_until;

static uint32_t crc32_table[256];

static void crc32_init(void)
{
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++)
            c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        crc32_table[i] = c;
    }
}

static uint32_t crc32_le(const unsigned char *p, size_t n)
{
    uint32_t c = 0xFFFFFFFFu;
    while (n--)
        c = crc32_table[(c ^ *p++) & 0xFF] ^ (c >> 8);
    return c ^ 0xFFFFFFFFu;
}

static void put_le32(unsigned char *p, uint32_t v)
{
    p[0] = (unsigned char)(v);
    p[1] = (unsigned char)(v >> 8);
    p[2] = (unsigned char)(v >> 16);
    p[3] = (unsigned char)(v >> 24);
}

static uint64_t now_us(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)ts.tv_nsec / 1000ULL;
}

static void program_config(void)
{
    uint64_t fs_dec = g_fs_dec;
    if (fs_dec == 0)
        fs_dec = 61440000ULL >> g_decim_log2;
    uint32_t rbw = (uint32_t)(fs_dec / (uint64_t)g_nfft);
    if (rbw == 0)
        rbw = 1;
    g_fs_dec = fs_dec;
    g_span_hz = (uint32_t)fs_dec;   /* the analyzed complex span is fs_dec */

    g_reg[SA_REG_CTRL / 4]       = 0x00000005u;          /* RX pass-through + SA enable */
    g_reg[SA_REG_DECIM / 4]      = g_decim_log2;
    g_reg[SA_REG_FFT_CFG / 4]    = ((g_log2n & 0xFu) << 4) | 0x00000001u; /* Hann */
    g_reg[SA_REG_FS_DEC / 4]     = (uint32_t)fs_dec;
    g_reg[SA_REG_RBW / 4]        = rbw;
    g_reg[SA_REG_SPAN / 4]       = g_span_hz;
    g_reg[SA_REG_CENTER_LO / 4]  = (uint32_t)(g_center_hz & 0xFFFFFFFFu);
    g_reg[SA_REG_CENTER_HI / 4]  = (uint32_t)(g_center_hz >> 32);
    g_reg[SA_REG_DETECTOR / 4]   = g_detector;
    g_reg[SA_REG_TRACE / 4]      = (uint32_t)(g_hold ? 2u : 0u);
    g_reg[SA_REG_TRIG_CFG / 4]   = g_trig_cfg;
    __sync_synchronize();
    fprintf(stderr, "sa_daemon: cfg fs_dec=%llu rbw=%u center=%llu decim_log2=%u\n",
            (unsigned long long)fs_dec, rbw, (unsigned long long)g_center_hz,
            g_decim_log2);
}

/* Build and send one frame to all subscribers; returns bytes sent. */
static size_t send_frame(int sock, struct sockaddr_in *subs, int nsubs,
                         uint32_t seq)
{
    uint32_t bank = g_reg[SA_REG_BANK / 4] & 1u;
    uint32_t drops = g_reg[SA_REG_DROPS / 4];
    uint32_t tb = g_reg[SA_REG_TRIG_TS / 4];
    uint32_t win_sel = g_reg[SA_REG_FFT_CFG / 4] & 0x7u;
    unsigned char *payload = malloc(16 * 4 + (size_t)g_nfft * 2);
    if (!payload)
        return 0;

    uint32_t peak_bin = g_reg[SA_REG_PEAK_BIN / 4] & 0xFFFFu;
    int16_t peak_db = (int16_t)(g_reg[SA_REG_PEAK_LEVEL / 4] & 0xFFFFu);
    uint32_t zs_reg = g_reg[SA_REG_ZSPAN / 4];
    /* Frame type comes from the PL (last committed frame), not the live
     * enable bit: an in-flight FFT frame can commit after ZSPAN is written. */
    int zs_en = (int)((g_reg[SA_REG_STATUS / 4] >> 3) & 1u);
    uint32_t zs_deem = (zs_reg >> 8) & 0x3Fu;
    uint32_t zs_rate = 0, zs_step_ns = 0;
    if (zs_en) {
        zs_rate = (uint32_t)(g_fs_dec >> zs_deem);
        if (zs_rate)
            zs_step_ns = (uint32_t)((1000000000ULL + zs_rate / 2) / zs_rate);
    }
    /* The PL engine reports natural-order bins (DC at index 0); the wire
     * frame is fftshifted (DC at N/2), so rotate the peak index too.
     * Zero-span frames carry time samples in order: no rotate/droop. */
    if (!zs_en)
        peak_bin = (peak_bin + (uint32_t)(g_nfft / 2)) & (uint32_t)(g_nfft - 1);

    /* One bin per 32-bit word; the int16 value is in the low half.
     * Apply the analytic CIC (N=4) droop correction so the displayed span is
     * flat: H(f) = [sin(pi f R/fs_in) / (R sin(pi f/fs_in))]^4. */
    int16_t *bins = (int16_t *)(payload + 64);
    uint32_t *snap = malloc((size_t)g_nfft * 4);
    if (!snap) { free(payload); return 0; }
    __sync_synchronize();
    memcpy(snap, (const void *)(g_buf + SA_BUF_BASE + bank * SA_BUF_BANK_STRIDE),
           (size_t)g_nfft * 4);
    /* The first bank flip permits reuse of the old bank. Check before
     * converting bins, while all frame metadata and samples are local. */
    __sync_synchronize();
    uint32_t seq_now = g_reg[SA_REG_SEQ / 4];
    if (seq_now != seq) {
        static uint32_t rejected;
        if ((rejected++ % 200u) == 0u)
            fprintf(stderr, "sa_daemon: rejected %u snapshots (seq %u -> %u)\n",
                    rejected, seq, seq_now);
        free(snap);
        free(payload);
        return 0;
    }
    /* Window power normalization: the PL FFT does not compensate the
     * window's mean-square gain, so add 10*log10(N / sum(w^2)) in 0.01 dB
     * (Hann 4.26 dB, Hamming 4.01, Blackman 5.16, Nuttall 5.92). This
     * matches the host libiio PSD normalization per bin. */
    static const int win_norm_db01[5] = { 0, 426, 401, 516, 592 };
    int win_db01 = (win_sel < 5u) ? win_norm_db01[win_sel] : 0;
    if (zs_en) {
        win_db01 = 0;
        for (int i = 0; i < g_nfft; i++)
            bins[i] = (int16_t)(snap[i] & 0xFFFFu);
    } else {
        double r = ldexp(1.0, (int)g_decim_log2);
        double fs_in = (double)g_fs_in;
        for (int i = 0; i < g_nfft; i++) {
            int k = (i + g_nfft / 2) & (g_nfft - 1);
            int16_t raw = (int16_t)(snap[i] & 0xFFFFu);
            double f = ((double)k - 0.5 * (double)g_nfft) *
                       ((double)g_fs_dec / (double)g_nfft);
            double af = fabs(f);
            double corr_db = 0.0;
            if (af > 1.0 && af < 0.5 * (double)g_fs_in) {
                double x = M_PI * af * r / fs_in;
                double den = r * sin(M_PI * af / fs_in);
                if (den > 1e-12) {
                    double ratio = sin(x) / den;
                    if (ratio > 1e-6)
                        corr_db = -80.0 * log10(ratio);
                }
            }
            if (corr_db < 0.0) corr_db = 0.0;
            if (corr_db > 40.0) corr_db = 40.0;
            int32_t lvl = (int32_t)raw + win_db01 + (int32_t)lround(corr_db * 100.0);
            if (lvl > 32767) lvl = 32767;
            if (lvl < -32768) lvl = -32768;
            bins[k] = (int16_t)lvl;
        }
    }
    free(snap);

    uint32_t crc = crc32_le((unsigned char *)bins, (size_t)g_nfft * 2);
    unsigned char *h = payload;
    put_le32(h + 0,  SA_FRAME_MAGIC);
    put_le32(h + 4,  (1u << 16) | 16u);
    put_le32(h + 8,  seq);
    put_le32(h + 12, (uint32_t)g_nfft);
    put_le32(h + 16, (uint32_t)g_nfft);
    put_le32(h + 20, (uint32_t)g_fs_dec);
    put_le32(h + 24, zs_en ? zs_rate : (uint32_t)(g_fs_dec / (uint64_t)g_nfft));
    put_le32(h + 28, (uint32_t)(g_center_hz & 0xFFFFFFFFu));
    put_le32(h + 32, (uint32_t)(g_center_hz >> 32));
    put_le32(h + 36, zs_en ? 0u : g_span_hz);
    put_le32(h + 40, ((g_detector & 0xFu) << 8) | (zs_en ? 1u : 0u));
    if (!zs_en) {
        int32_t pk = (int32_t)peak_db + win_db01;
        if (pk > 32767) pk = 32767;
        if (pk < -32768) pk = -32768;
        peak_db = (int16_t)pk;
    }
    put_le32(h + 44, ((uint32_t)peak_bin << 16) | (uint16_t)peak_db);
    uint32_t trig_ts = 0;
    if (zs_en) {
        if (tb != 0xFFFFFFFFu && tb < (uint32_t)g_nfft)
            trig_ts = (uint32_t)((uint64_t)tb * zs_step_ns);
    }
    put_le32(h + 48, trig_ts);      /* trigger timestamp (ns, zero-span) */
    put_le32(h + 52, drops);
    put_le32(h + 56, crc);
    put_le32(h + 60, zs_step_ns);

    size_t len = 64 + (size_t)g_nfft * 2;
    for (int i = 0; i < nsubs; i++)
        sendto(sock, payload, len, 0, (struct sockaddr *)&subs[i], sizeof(subs[i]));
    free(payload);
    return len;
}

static void handle_cmd(const char *msg, struct sockaddr_in *peer,
                       struct sockaddr_in *subs, int *nsubs)
{
    if (strncmp(msg, "SAFFSUB", 7) == 0) {
        for (int i = 0; i < *nsubs; i++)
            if (subs[i].sin_addr.s_addr == peer->sin_addr.s_addr &&
                subs[i].sin_port == peer->sin_port)
                return;
        if (*nsubs < SA_MAX_SUBS) {
            subs[*nsubs] = *peer;
            (*nsubs)++;
            fprintf(stderr, "sa_daemon: subscriber %s:%u\n",
                    inet_ntoa(peer->sin_addr), ntohs(peer->sin_port));
        }
    } else if (strncmp(msg, "SAFFSTOP", 8) == 0) {
        for (int i = 0; i < *nsubs; i++) {
            if (subs[i].sin_addr.s_addr == peer->sin_addr.s_addr &&
                subs[i].sin_port == peer->sin_port) {
                subs[i] = subs[*nsubs - 1];
                (*nsubs)--;
                break;
            }
        }
    } else if (strncmp(msg, "SAFFCFG", 7) == 0) {
        unsigned long long center = 0;
        unsigned span = 0, dec = 0, fsin = 0;
        if (sscanf(msg + 7, "%llu %u %u %u", &center, &span, &dec, &fsin) >= 2) {
            (void)span;   /* fs_dec defines the span; kept for protocol compatibility */
            g_center_hz = center;
            if (dec <= 8)
                g_decim_log2 = dec;
            if (fsin) {
                g_fs_in = fsin;
                g_fs_dec = (uint64_t)fsin >> g_decim_log2;
            }
            program_config();
        }
    } else if (strncmp(msg, "SAFFZS", 6) == 0) {
        int en = 0; unsigned deem = 6;
        if (sscanf(msg + 6, "%d %u", &en, &deem) >= 1) {
            if (deem < 4) deem = 4;
            if (deem > 10) deem = 10;
            g_reg[SA_REG_ZSPAN / 4] = ((uint32_t)deem << 8) | (uint32_t)(en ? 1 : 0);
        }
    } else if (strncmp(msg, "SAFFTRIG", 8) == 0) {
        int en = 0, edge = 0, level = 0;
        if (sscanf(msg + 8, "%d %d %d", &en, &edge, &level) >= 1) {
            g_trig_cfg = (((uint32_t)level & 0xFFFFu) << 16) |
                         ((edge ? 1u : 0u) << 1) | (en ? 1u : 0u);
            g_reg[SA_REG_TRIG_CFG / 4] = g_trig_cfg;
        }
    } else if (strncmp(msg, "SAFFHOLD", 8) == 0) {
        g_hold = (strchr(msg + 8, '1') != NULL);
        g_reg[SA_REG_TRACE / 4] = (uint32_t)(g_hold ? 2u : 0u);
    } else if (strncmp(msg, "SAFFHCLR", 8) == 0) {
        /* Hold off so the running frame overwrites the whole hold RAM, then
         * re-enable after several frame periods (40 ms is >9 frames at
         * 960 kHz; 150 ms keeps margin). */
        g_reg[SA_REG_TRACE / 4] = 0u;
        g_hclr_until = now_us() + 150000ULL;
    } else if (strncmp(msg, "SAFFGO", 6) == 0) {
        g_force = 1;
    }
}

int main(int argc, char **argv)
{
    uint32_t udp_port = SA_UDP_PORT_DEF;
    uint64_t fs_in = 61440000ULL;
    double fps = 30.0;
    int one_shot = 0;
    int opt;

    while ((opt = getopt(argc, argv, "p:r:d:c:f:s:1h")) != -1) {
        switch (opt) {
        case 'p': udp_port = (uint32_t)strtoul(optarg, NULL, 0); break;
        case 'r': fs_in = strtoull(optarg, NULL, 0); break;
        case 'd': g_decim_log2 = (uint32_t)strtoul(optarg, NULL, 0); break;
        case 'c': g_center_hz = strtoull(optarg, NULL, 0); break;
        case 'f': fps = atof(optarg); break;
        case '1': one_shot = 1; break;
        case 'h':
        default:
            fprintf(stderr,
                    "usage: %s [-p udp_port] [-r fs_in_hz] [-d decim_log2]\n"
                    "          [-c center_hz] [-f fps] [-1]\n",
                    argv[0]);
            return (opt == 'h') ? 0 : 2;
        }
    }
    if (fps <= 0.0)
        fps = 1000.0;

    int memfd = open("/dev/mem", O_RDWR | O_SYNC);
    if (memfd < 0) {
        perror("sa_daemon: open /dev/mem");
        return 1;
    }
    void *map = mmap(NULL, SA_AXI_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED,
                     memfd, (off_t)SA_AXI_BASE);
    if (map == MAP_FAILED) {
        perror("sa_daemon: mmap");
        return 1;
    }
    g_reg = (volatile uint32_t *)map;
    g_buf = (unsigned char *)map;

    if (g_reg[0] != SA_MAGIC) {
        fprintf(stderr, "sa_daemon: bad MAGIC 0x%08x (sa_fft bitstream loaded?)\n",
                g_reg[0]);
        return 1;
    }
    uint32_t version = g_reg[1];
    fprintf(stderr, "sa_daemon: MAGIC ok, VERSION 0x%08x\n", version);
    {
        /* FFT_CFG[7:4] readback returns the build's log2(FFT size) */
        uint32_t l2 = (g_reg[SA_REG_FFT_CFG / 4] >> 4) & 0xFu;
        if (l2 > 13u) {
            fprintf(stderr, "sa_daemon: FFT exceeds spectrum bank capacity\n");
            return 1;
        }
        if (l2 >= 8u) {
            g_log2n = l2;
            g_nfft = 1 << l2;
        }
        fprintf(stderr, "sa_daemon: PL FFT size %d (log2N=%u)\n", g_nfft, g_log2n);
    }

    crc32_init();
    g_fs_in = fs_in;
    g_fs_dec = fs_in >> g_decim_log2;
    if (g_span_hz == 0)
        g_span_hz = (uint32_t)g_fs_dec;
    program_config();
    g_reg[SA_REG_ZSPAN / 4] = 0u;

    int sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) {
        perror("sa_daemon: socket");
        return 1;
    }
    int one = 1;
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(udp_port);
    if (bind(sock, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        perror("sa_daemon: bind");
        return 1;
    }
    fcntl(sock, F_SETFL, O_NONBLOCK);

    struct sockaddr_in subs[SA_MAX_SUBS];
    int nsubs = 0;
    uint64_t next_send = 0;
    uint64_t period_us = (uint64_t)(1000000.0 / fps);
    uint32_t seq_last = 0;
    int seen = 0;
    char msg[256];

    for (;;) {
        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        ssize_t n = recvfrom(sock, msg, sizeof(msg) - 1, 0,
                             (struct sockaddr *)&peer, &plen);
        if (n > 0) {
            msg[n] = '\0';
            handle_cmd(msg, &peer, subs, &nsubs);
        }

        if (g_hclr_until && now_us() >= g_hclr_until) {
            g_reg[SA_REG_TRACE / 4] = (uint32_t)(g_hold ? 2u : 0u);
            g_hclr_until = 0;
        }
        uint32_t seq = g_reg[SA_REG_SEQ / 4];
        int have_new = seen ? seq != seq_last : seq != 0;
        uint64_t t = now_us();

        if (nsubs > 0 && have_new && (g_force || t >= next_send)) {
            if (send_frame(sock, subs, nsubs, seq) > 0) {
                seq_last = seq;
                seen = 1;
                g_force = 0;
                next_send = t + period_us;
                if (one_shot)
                    break;
            }
        }
        if (nsubs == 0)
            seen = 0;
        usleep(200);
    }

    munmap(map, SA_AXI_SIZE);
    close(memfd);
    close(sock);
    return 0;
}
