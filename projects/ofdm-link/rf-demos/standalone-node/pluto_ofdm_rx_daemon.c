#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

/*
 * Standalone Cortex-A9 PS+PL OFDM RX mailbox daemon for PlutoSky 7020
 * (user_slot_ofdm_phy @ 0x43C0_0000, 4 KiB AXI4-Lite window).
 *
 * Register bitfields match projects/fpga-platform/rtl/ofdm_phy/ofdm_rx_decoder.v
 * and projects/fpga-platform/docs/ofdm-phy-slot.md:
 *   0x00 MAGIC_ID             : 0x44464531 ("DFE1")
 *   0x04 VERSION              : >= 0x00040002 (v4.0+ decoder; >= 0x00040202 adds 0x88 SFO)
 *   0x74 OFDM_LSIG_CNT        : RO 32-bit
 *   0x78 OFDM_FCS_OK_CNT      : RO 32-bit
 *   0x7C OFDM_FCS_BAD_CNT     : RO 32-bit
 *   0x80 OFDM_LAST_SIG        : RO 32-bit
 *   0x84 OFDM_PKT_FIFO_STATUS : RO/W1P
 *          [31]    cur_fcs_ok
 *          [30]    cur_he_flag
 *          [27:24] cur_rate_code
 *          [23]    pkt_overflow
 *          [22:20] pkt_avail_cnt[2:0] (0..4)
 *          [19:12] reserved (0)
 *          [11:0]  cur_psdu_len (4..2044)
 *          Write 0x00000001 to pop the head packet slot.
 *   0x88 OFDM_SFO_STATUS      : RO (VERSION >= 0x00040202)
 *          [31:24] total_slips (uint8)
 *          [23:16] last_net_slips (int8)
 *          [15:0]  last_omega_q26 (int16, Q20.6 BAM20/sym)
 *   0x800..0xFFC PKT_MAILBOX  : 512 x 32-bit little-endian PSDU words
 */

#define OFDM_DEFAULT_PHYS_ADDR    0x43C00000UL
#define OFDM_MMIO_WINDOW_BYTES    4096U
#define OFDM_MAGIC_EXPECTED       0x44464531U
#define OFDM_MIN_VERSION          0x00040002U
#define OFDM_SFO_MIN_VERSION      0x00040202U

#define REG_MAGIC_ID              0x00U
#define REG_VERSION               0x04U
#define REG_OFDM_LSIG_CNT         0x74U
#define REG_OFDM_FCS_OK_CNT       0x78U
#define REG_OFDM_FCS_BAD_CNT      0x7CU
#define REG_OFDM_LAST_SIG         0x80U
#define REG_OFDM_PKT_FIFO_STATUS  0x84U
#define REG_OFDM_SFO_STATUS       0x88U
#define REG_PKT_MAILBOX_BASE      0x800U

#define PSDU_MIN_BYTES            4U
#define PSDU_MAX_BYTES            2044U

static volatile sig_atomic_t g_stop = 0;

static void handle_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

typedef struct {
    const char *mmio_file;
    const char *udp_dest;
    const char *out_dir;
    uint64_t phys_addr;
    uint64_t max_polls;
    unsigned int poll_us;
} daemon_cfg_t;

typedef struct {
    uint32_t magic_id;
    uint32_t version;
    uint64_t polls;
    uint64_t packets_ok;
    uint64_t packets_dropped_fcs;
    uint64_t packets_dropped_len;
    uint64_t bytes_forwarded;
    uint64_t udp_sent;
    uint64_t udp_errors;
    uint64_t files_written;
    uint64_t file_errors;
    uint64_t overflow_events;
    int overflow_latched;
    int prev_overflow;
    uint32_t last_rate_code;
    int last_rate_mbps;
    int last_he_flag;
    uint32_t last_psdu_len;
    uint32_t lsig_cnt;
    uint32_t fcs_ok_cnt;
    uint32_t fcs_bad_cnt;
    uint32_t last_sig;
    uint32_t sfo_raw;
    uint8_t total_slips;
    int last_net_slips;
    int last_omega_q26;
    double ppm_est;
} daemon_stats_t;

static uint32_t mmio_read32(const volatile uint32_t *mmio32, uint32_t byte_off) {
    return mmio32[byte_off >> 2];
}

static void mmio_write32(volatile uint32_t *mmio32, uint32_t byte_off, uint32_t val) {
    mmio32[byte_off >> 2] = val;
}

static int rate_code_to_mbps(uint32_t rc) {
    switch (rc & 0xFU) {
        case 0xBU: return 6;
        case 0xFU: return 9;
        case 0xAU: return 12;
        case 0xEU: return 18;
        case 0x9U: return 24;
        case 0xDU: return 36;
        case 0x8U: return 48;
        case 0xCU: return 54;
        default:   return 0;
    }
}

static void sleep_us(unsigned int us) {
    if (us == 0U) {
        return;
    }
    struct timespec req;
    req.tv_sec = (time_t)(us / 1000000U);
    req.tv_nsec = (long)((us % 1000000U) * 1000U);
    while (nanosleep(&req, &req) == -1 && errno == EINTR && !g_stop) {
    }
}

static int parse_u64(const char *s, int base, uint64_t *out) {
    if (!s || s[0] == '\0') {
        return -1;
    }
    char *end = NULL;
    errno = 0;
    unsigned long long v = strtoull(s, &end, base);
    if (errno != 0 || end == s || *end != '\0') {
        return -1;
    }
    *out = (uint64_t)v;
    return 0;
}

static int parse_udp_dest(const char *arg, struct sockaddr_in *addr_out) {
    const char *colon = strrchr(arg, ':');
    if (!colon || colon == arg || colon[1] == '\0') {
        return -1;
    }
    size_t ip_len = (size_t)(colon - arg);
    if (ip_len >= INET_ADDRSTRLEN) {
        return -1;
    }
    char ip_buf[INET_ADDRSTRLEN];
    memcpy(ip_buf, arg, ip_len);
    ip_buf[ip_len] = '\0';

    uint64_t port_u64 = 0;
    if (parse_u64(colon + 1, 10, &port_u64) != 0 || port_u64 == 0 || port_u64 > 65535ULL) {
        return -1;
    }

    memset(addr_out, 0, sizeof(*addr_out));
    addr_out->sin_family = AF_INET;
    addr_out->sin_port = htons((uint16_t)port_u64);
    if (inet_pton(AF_INET, ip_buf, &addr_out->sin_addr) != 1) {
        return -1;
    }
    return 0;
}

static int ensure_out_dir(const char *dir) {
    struct stat st;
    if (stat(dir, &st) == 0) {
        return S_ISDIR(st.st_mode) ? 0 : -1;
    }
    if (mkdir(dir, 0755) == 0) {
        return 0;
    }
    if (errno == EEXIST && stat(dir, &st) == 0 && S_ISDIR(st.st_mode)) {
        return 0;
    }
    return -1;
}

static int write_psdu_file(const char *out_dir, uint64_t seq, const uint8_t *buf, uint32_t len) {
    char path[4096];
    int n = snprintf(path, sizeof(path), "%s/pkt_%06" PRIu64 ".bin", out_dir, seq);
    if (n < 0 || (size_t)n >= sizeof(path)) {
        return -1;
    }
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        return -1;
    }
    size_t off = 0;
    while (off < (size_t)len) {
        ssize_t wr = write(fd, buf + off, (size_t)len - off);
        if (wr < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return -1;
        }
        off += (size_t)wr;
    }
    if (close(fd) != 0) {
        return -1;
    }
    return 0;
}

static void decode_sfo_telemetry(uint32_t sfo_raw, daemon_stats_t *st) {
    uint8_t total_slips = (uint8_t)((sfo_raw >> 24) & 0xFFU);
    uint8_t net_u8 = (uint8_t)((sfo_raw >> 16) & 0xFFU);
    int last_net = (net_u8 & 0x80U) ? ((int)net_u8 - 256) : (int)net_u8;
    uint16_t om_u16 = (uint16_t)(sfo_raw & 0xFFFFU);
    int last_om = (om_u16 & 0x8000U) ? ((int)om_u16 - 65536) : (int)om_u16;

    st->sfo_raw = sfo_raw;
    st->total_slips = total_slips;
    st->last_net_slips = last_net;
    st->last_omega_q26 = last_om;
    /* Q20.6 BAM20/symbol over 80-sample OFDM symbol and 64-pt FFT: 64 * 80 * 16384 = 83886080 */
    st->ppm_est = ((double)last_om / 64.0 / (80.0 * 16384.0)) * 1e6;
}

static int drain_available_slots(const daemon_cfg_t *cfg,
                                 volatile uint32_t *mmio32,
                                 int udp_sock,
                                 const struct sockaddr_in *udp_addr,
                                 daemon_stats_t *st,
                                 int is_mmio_file) {
    int processed = 0;
    uint8_t psdu_buf[2048];
    const int max_burst = is_mmio_file ? 1 : 16;

    for (int iter = 0; iter < max_burst && !g_stop; iter++) {
        uint32_t fifo_st = mmio_read32(mmio32, REG_OFDM_PKT_FIFO_STATUS);
        uint32_t avail = (fifo_st >> 20) & 0x7U;
        int overflow = (int)((fifo_st >> 23) & 0x1U);

        if (overflow) {
            st->overflow_latched = 1;
            if (!st->prev_overflow) {
                st->overflow_events++;
            }
        }
        st->prev_overflow = overflow;

        if (avail == 0U) {
            break;
        }

        uint32_t fcs_ok = (fifo_st >> 31) & 0x1U;
        uint32_t he_flag = (fifo_st >> 30) & 0x1U;
        uint32_t rate_code = (fifo_st >> 24) & 0xFU;
        uint32_t psdu_len = fifo_st & 0xFFFU;

        if (fcs_ok && psdu_len >= PSDU_MIN_BYTES && psdu_len <= PSDU_MAX_BYTES) {
            uint32_t nwords = (psdu_len + 3U) / 4U;
            for (uint32_t w = 0; w < nwords; w++) {
                uint32_t word = mmio_read32(mmio32, REG_PKT_MAILBOX_BASE + w * 4U);
                psdu_buf[w * 4U + 0U] = (uint8_t)(word & 0xFFU);
                psdu_buf[w * 4U + 1U] = (uint8_t)((word >> 8) & 0xFFU);
                psdu_buf[w * 4U + 2U] = (uint8_t)((word >> 16) & 0xFFU);
                psdu_buf[w * 4U + 3U] = (uint8_t)((word >> 24) & 0xFFU);
            }

            if (udp_sock >= 0) {
                ssize_t sent = sendto(udp_sock, psdu_buf, (size_t)psdu_len, 0,
                                      (const struct sockaddr *)udp_addr,
                                      (socklen_t)sizeof(*udp_addr));
                if (sent == (ssize_t)psdu_len) {
                    st->udp_sent++;
                } else {
                    st->udp_errors++;
                }
            }

            if (cfg->out_dir != NULL) {
                if (write_psdu_file(cfg->out_dir, st->packets_ok, psdu_buf, psdu_len) == 0) {
                    st->files_written++;
                } else {
                    st->file_errors++;
                }
            }

            st->packets_ok++;
            st->bytes_forwarded += psdu_len;
            st->last_rate_code = rate_code;
            st->last_rate_mbps = rate_code_to_mbps(rate_code);
            st->last_he_flag = (int)he_flag;
            st->last_psdu_len = psdu_len;
        } else if (!fcs_ok) {
            st->packets_dropped_fcs++;
        } else {
            st->packets_dropped_len++;
        }

        /* Pop head slot (W1P bit 0 at 0x84) */
        mmio_write32(mmio32, REG_OFDM_PKT_FIFO_STATUS, 0x00000001U);
        processed++;
    }

    return processed;
}

static void snapshot_telemetry(volatile uint32_t *mmio32, daemon_stats_t *st) {
    st->lsig_cnt = mmio_read32(mmio32, REG_OFDM_LSIG_CNT);
    st->fcs_ok_cnt = mmio_read32(mmio32, REG_OFDM_FCS_OK_CNT);
    st->fcs_bad_cnt = mmio_read32(mmio32, REG_OFDM_FCS_BAD_CNT);
    st->last_sig = mmio_read32(mmio32, REG_OFDM_LAST_SIG);
    if (st->version >= OFDM_SFO_MIN_VERSION) {
        decode_sfo_telemetry(mmio_read32(mmio32, REG_OFDM_SFO_STATUS), st);
    }
}

static void print_json_status(const daemon_stats_t *st) {
    printf("{");
    printf("\"magic_id\":\"0x%08" PRIX32 "\",", st->magic_id);
    printf("\"version\":\"0x%08" PRIX32 "\",", st->version);
    printf("\"polls\":%" PRIu64 ",", st->polls);
    printf("\"packets_ok\":%" PRIu64 ",", st->packets_ok);
    printf("\"packets_dropped_fcs\":%" PRIu64 ",", st->packets_dropped_fcs);
    printf("\"packets_dropped_len\":%" PRIu64 ",", st->packets_dropped_len);
    printf("\"bytes_forwarded\":%" PRIu64 ",", st->bytes_forwarded);
    printf("\"udp_sent\":%" PRIu64 ",", st->udp_sent);
    printf("\"udp_errors\":%" PRIu64 ",", st->udp_errors);
    printf("\"files_written\":%" PRIu64 ",", st->files_written);
    printf("\"file_errors\":%" PRIu64 ",", st->file_errors);
    printf("\"overflow_seen\":%s,", st->overflow_latched ? "true" : "false");
    printf("\"overflow_events\":%" PRIu64 ",", st->overflow_events);
    printf("\"last_rate_code\":%" PRIu32 ",", st->last_rate_code);
    printf("\"last_rate_mbps\":%d,", st->last_rate_mbps);
    printf("\"last_he_flag\":%s,", st->last_he_flag ? "true" : "false");
    printf("\"last_psdu_len\":%" PRIu32 ",", st->last_psdu_len);
    printf("\"lsig_cnt\":%" PRIu32 ",", st->lsig_cnt);
    printf("\"fcs_ok_cnt\":%" PRIu32 ",", st->fcs_ok_cnt);
    printf("\"fcs_bad_cnt\":%" PRIu32 ",", st->fcs_bad_cnt);
    printf("\"last_sig\":\"0x%08" PRIX32 "\",", st->last_sig);
    if (st->version >= OFDM_SFO_MIN_VERSION) {
        printf("\"sfo\":{");
        printf("\"raw\":\"0x%08" PRIX32 "\",", st->sfo_raw);
        printf("\"total_slips\":%u,", (unsigned int)st->total_slips);
        printf("\"last_net_slips\":%d,", st->last_net_slips);
        printf("\"last_omega_q26\":%d,", st->last_omega_q26);
        printf("\"ppm_est\":%.6f", st->ppm_est);
        printf("}");
    } else {
        printf("\"sfo\":null");
    }
    printf("}\n");
    fflush(stdout);
}

static void print_usage(const char *prog) {
    fprintf(stderr,
            "Usage: %s [options]\n"
            "  --mmio-file <path>   Use 4 KiB backing file instead of /dev/mem\n"
            "  --phys-addr <hex>    Physical base address for /dev/mem (default 0x43C00000)\n"
            "  --udp-dest <ip:port> Forward validated PSDUs via UDP datagram\n"
            "  --out-dir <dir>      Write validated PSDUs to <dir>/pkt_XXXXXX.bin\n"
            "  --once               Run a single poll cycle and exit\n"
            "  --max-polls <N>      Stop after N poll cycles (0 = until SIGINT/SIGTERM)\n"
            "  --poll-us <us>       Poll interval in microseconds when idle (default 500)\n"
            "  -h, --help           Show this help\n",
            prog);
}

int main(int argc, char **argv) {
    daemon_cfg_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.phys_addr = OFDM_DEFAULT_PHYS_ADDR;
    cfg.max_polls = 0;
    cfg.poll_us = 500U;

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "-h") == 0 || strcmp(a, "--help") == 0) {
            print_usage(argv[0]);
            return 0;
        } else if (strcmp(a, "--mmio-file") == 0 && i + 1 < argc) {
            cfg.mmio_file = argv[++i];
        } else if (strcmp(a, "--phys-addr") == 0 && i + 1 < argc) {
            if (parse_u64(argv[++i], 0, &cfg.phys_addr) != 0) {
                fprintf(stderr, "error: invalid --phys-addr\n");
                return 2;
            }
        } else if (strcmp(a, "--udp-dest") == 0 && i + 1 < argc) {
            cfg.udp_dest = argv[++i];
        } else if (strcmp(a, "--out-dir") == 0 && i + 1 < argc) {
            cfg.out_dir = argv[++i];
        } else if (strcmp(a, "--once") == 0) {
            cfg.max_polls = 1;
        } else if (strcmp(a, "--max-polls") == 0 && i + 1 < argc) {
            if (parse_u64(argv[++i], 10, &cfg.max_polls) != 0) {
                fprintf(stderr, "error: invalid --max-polls\n");
                return 2;
            }
        } else if (strcmp(a, "--poll-us") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 10, &val) != 0 || val > 10000000ULL) {
                fprintf(stderr, "error: invalid --poll-us\n");
                return 2;
            }
            cfg.poll_us = (unsigned int)val;
        } else {
            fprintf(stderr, "error: unknown or incomplete option '%s'\n", a);
            print_usage(argv[0]);
            return 2;
        }
    }

    struct sockaddr_in udp_addr;
    int udp_sock = -1;
    if (cfg.udp_dest != NULL) {
        if (parse_udp_dest(cfg.udp_dest, &udp_addr) != 0) {
            fprintf(stderr, "error: invalid --udp-dest '%s' (expected <ipv4>:<port>)\n", cfg.udp_dest);
            return 2;
        }
        udp_sock = socket(AF_INET, SOCK_DGRAM, 0);
        if (udp_sock < 0) {
            fprintf(stderr, "error: socket() failed: %s\n", strerror(errno));
            return 1;
        }
    }

    if (cfg.out_dir != NULL) {
        if (ensure_out_dir(cfg.out_dir) != 0) {
            fprintf(stderr, "error: cannot access/create --out-dir '%s': %s\n",
                    cfg.out_dir, strerror(errno));
            if (udp_sock >= 0) close(udp_sock);
            return 1;
        }
    }

    int is_mmio_file = (cfg.mmio_file != NULL);
    int mmio_fd = -1;
    void *map_base = MAP_FAILED;
    size_t map_len = OFDM_MMIO_WINDOW_BYTES;
    off_t page_off = 0;

    if (is_mmio_file) {
        mmio_fd = open(cfg.mmio_file, O_RDWR);
        if (mmio_fd < 0) {
            fprintf(stderr, "error: open('%s') failed: %s\n", cfg.mmio_file, strerror(errno));
            if (udp_sock >= 0) close(udp_sock);
            return 1;
        }
        struct stat st;
        if (fstat(mmio_fd, &st) != 0 || st.st_size < (off_t)OFDM_MMIO_WINDOW_BYTES) {
            fprintf(stderr, "error: mmio-file '%s' must be >= %u bytes\n",
                    cfg.mmio_file, OFDM_MMIO_WINDOW_BYTES);
            close(mmio_fd);
            if (udp_sock >= 0) close(udp_sock);
            return 1;
        }
        map_base = mmap(NULL, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, mmio_fd, 0);
    } else {
        long page_sz = sysconf(_SC_PAGESIZE);
        if (page_sz <= 0) {
            page_sz = 4096L;
        }
        uint64_t page_mask = (uint64_t)page_sz - 1ULL;
        off_t page_base = (off_t)(cfg.phys_addr & ~page_mask);
        page_off = (off_t)(cfg.phys_addr & page_mask);
        map_len = (size_t)page_off + OFDM_MMIO_WINDOW_BYTES;

        mmio_fd = open("/dev/mem", O_RDWR | O_SYNC);
        if (mmio_fd < 0) {
            fprintf(stderr, "error: open('/dev/mem') failed: %s\n", strerror(errno));
            if (udp_sock >= 0) close(udp_sock);
            return 1;
        }
        map_base = mmap(NULL, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, mmio_fd, page_base);
    }

    if (map_base == MAP_FAILED) {
        fprintf(stderr, "error: mmap() failed: %s\n", strerror(errno));
        close(mmio_fd);
        if (udp_sock >= 0) close(udp_sock);
        return 1;
    }

    volatile uint32_t *mmio32 = (volatile uint32_t *)(volatile void *)((volatile uint8_t *)map_base + page_off);

    daemon_stats_t stats;
    memset(&stats, 0, sizeof(stats));
    stats.magic_id = mmio_read32(mmio32, REG_MAGIC_ID);
    stats.version = mmio_read32(mmio32, REG_VERSION);

    if (stats.magic_id != OFDM_MAGIC_EXPECTED) {
        fprintf(stderr, "error: unexpected MAGIC_ID 0x%08" PRIX32 " (expected 0x%08X)\n",
                stats.magic_id, OFDM_MAGIC_EXPECTED);
        munmap(map_base, map_len);
        close(mmio_fd);
        if (udp_sock >= 0) close(udp_sock);
        return 1;
    }
    if (stats.version < OFDM_MIN_VERSION) {
        fprintf(stderr, "error: unsupported VERSION 0x%08" PRIX32 " (require >= 0x%08X)\n",
                stats.version, OFDM_MIN_VERSION);
        munmap(map_base, map_len);
        close(mmio_fd);
        if (udp_sock >= 0) close(udp_sock);
        return 1;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    while (!g_stop) {
        int processed = drain_available_slots(&cfg, mmio32, udp_sock, &udp_addr, &stats, is_mmio_file);
        stats.polls++;

        if (cfg.max_polls > 0 && stats.polls >= cfg.max_polls) {
            break;
        }
        if (!g_stop && (is_mmio_file || processed == 0)) {
            sleep_us(cfg.poll_us);
        }
    }

    snapshot_telemetry(mmio32, &stats);
    print_json_status(&stats);

    munmap(map_base, map_len);
    close(mmio_fd);
    if (udp_sock >= 0) {
        close(udp_sock);
    }
    return 0;
}
