#define _POSIX_C_SOURCE 200809L

#include "ofdm_standalone_common.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>

/*
 * Standalone Cortex-A9 PS+PL OFDM TX mailbox daemon for PlutoSky 7020
 * (user_slot_ofdm_trx_siso @ 0x43C0_0000, 4 KiB AXI4-Lite window).
 *
 * Register contract (VERSION >= 0x00050002):
 *   0x00 MAGIC_ID        : 0x44464531 ("DFE1")
 *   0x04 VERSION         : >= 0x00050002
 *   0x90 OFDM_TX_CTRL    : [0] tx_phy_en, [1] tx_start (W1P),
 *                          [5:2] tx_rate_code, [14:8] tx_scram_seed (0x5D),
 *                          [27:16] tx_gain_q10 (1024 = 1.0x)
 *   0x94 OFDM_TX_LEN     : [11:0] tx_psdu_len (4..2044 incl 4B FCS),
 *                          [27:16] tx_inter_gap (64..4095, default 512)
 *   0x98 OFDM_TX_STATUS  : [0] tx_busy, [1] tx_fifo_afull,
 *                          [31:16] tx_pkt_done_cnt
 *   0x800..0xFFC MAILBOX : 512 x 32-bit LE TX PSDU words on AXI write
 */

#define ALAMOUTI_VERSION 0x00060004U
#define TX_MODE_IDLE      0
#define TX_MODE_BENCH     1
#define TX_MODE_UDP       2
#define TX_MODE_FILE      3
#define TX_MODE_OLRV_LOOP 4

#define OFTA_MAX_FILE_BYTES    (64U * 1024U * 1024U)
#define OLRV_PAYLOAD_LEN       1148U
#define OLRV_MAX_LOOP_FILE_BYTES (16U * 1024U * 1024U)

static volatile sig_atomic_t g_stop = 0;

static void handle_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

typedef struct {
    const char *mmio_file;
    const char *udp_listen;
    const char *send_file;
    const char *loop_olrv_file;
    uint64_t phys_addr;
    int mode;
    int rate_mbps;
    uint32_t rate_code;
    uint32_t gain_q10;
    uint32_t gap_smp;
    unsigned int gap_us;
    uint32_t scram_seed;
    int keep_tx_phy_en;
    uint64_t bench_frames;
    uint32_t bench_len;
    uint64_t max_packets;
    uint32_t repeats;
    uint32_t eof_beacons;
    int has_session_id;
    uint16_t session_id;
} tx_cfg_t;

typedef struct {
    uint32_t magic_id;
    uint32_t version;
    int tx_phy_en_on_exit;
    uint64_t packets_tx;
    uint64_t bytes_tx;
    uint64_t payload_bytes_tx;
    uint64_t udp_rx_packets;
    uint64_t udp_rx_dropped;
    uint64_t ofta_meta_tx;
    uint64_t ofta_data_tx;
    uint64_t ofta_beacons_tx;
    uint16_t ofta_session_id;
    uint32_t ofta_file_bytes;
    uint32_t ofta_total_chunks;
    int has_ofta_sha256;
    char ofta_sha256_hex[65];
    uint64_t tx_errors;
    uint32_t tx_status_raw;
    int tx_busy;
    int tx_fifo_afull;
    uint32_t tx_pkt_done_cnt;
} tx_stats_t;

static uint32_t build_tx_ctrl_word(const tx_cfg_t *cfg, int tx_phy_en, int tx_start) {
    uint32_t val = 0U;
    if (tx_phy_en) {
        val |= 0x1U;
    }
    if (tx_start) {
        val |= 0x2U;
    }
    val |= (cfg->rate_code & 0xFU) << 2;
    val |= (cfg->scram_seed & 0x7FU) << 8;
    val |= (cfg->gain_q10 & 0xFFFU) << 16;
    return val;
}

static int wait_tx_ready(volatile uint32_t *mmio32,
                         int is_mmio_file,
                         unsigned int timeout_ms,
                         int check_start_clr) {
    unsigned int poll_us = is_mmio_file ? 200U : 10U;
    unsigned int max_iters = (timeout_ms * 1000U) / poll_us;
    if (max_iters == 0U) {
        max_iters = 1U;
    }

    for (unsigned int i = 0; i < max_iters; i++) {
        uint32_t st = mmio_read32(mmio32, REG_OFDM_TX_STATUS);
        int busy = (int)(st & 0x1U);
        int start_pending = 0;
        if (check_start_clr && is_mmio_file) {
            uint32_t ctrl = mmio_read32(mmio32, REG_OFDM_TX_CTRL);
            start_pending = (int)((ctrl >> 1) & 0x1U);
        }
        if (!busy && !start_pending) {
            return 0;
        }
        if (g_stop) {
            return -1;
        }
        sleep_us_interruptible(poll_us, &g_stop);
    }
    return -1;
}

static int tx_send_psdu(const tx_cfg_t *cfg,
                        volatile uint32_t *mmio32,
                        int is_mmio_file,
                        const uint8_t *psdu,
                        uint32_t psdu_len,
                        uint32_t payload_len,
                        tx_stats_t *st) {
    if (psdu_len < PSDU_MIN_BYTES || psdu_len > PSDU_MAX_BYTES) {
        st->tx_errors++;
        return -1;
    }

    if (wait_tx_ready(mmio32, is_mmio_file, 2000U, 1) != 0) {
        st->tx_errors++;
        return -1;
    }

    uint32_t nwords = (psdu_len + 3U) / 4U;
    for (uint32_t w = 0; w < nwords; w++) {
        uint32_t base = w * 4U;
        uint32_t b0 = (base + 0U < psdu_len) ? (uint32_t)psdu[base + 0U] : 0U;
        uint32_t b1 = (base + 1U < psdu_len) ? (uint32_t)psdu[base + 1U] : 0U;
        uint32_t b2 = (base + 2U < psdu_len) ? (uint32_t)psdu[base + 2U] : 0U;
        uint32_t b3 = (base + 3U < psdu_len) ? (uint32_t)psdu[base + 3U] : 0U;
        uint32_t word = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
        mmio_write32(mmio32, REG_PKT_MAILBOX_BASE + w * 4U, word);
    }

    uint32_t len_reg = ((cfg->gap_smp & 0xFFFU) << 16) | (psdu_len & 0xFFFU);
    mmio_write32(mmio32, REG_OFDM_TX_LEN, len_reg);

    uint32_t ctrl_start = build_tx_ctrl_word(cfg, 1, 1);
    mmio_write32(mmio32, REG_OFDM_TX_CTRL, ctrl_start);

    st->packets_tx++;
    st->bytes_tx += psdu_len;
    st->payload_bytes_tx += payload_len;

    if (cfg->gap_us > 0U && !g_stop) {
        sleep_us_interruptible(cfg->gap_us, &g_stop);
    }
    return 0;
}

static int tx_send_payload_with_fcs(const tx_cfg_t *cfg,
                                    volatile uint32_t *mmio32,
                                    int is_mmio_file,
                                    const uint8_t *payload,
                                    uint32_t payload_len,
                                    tx_stats_t *st) {
    if (payload_len == 0U || payload_len > PSDU_MAX_PAYLOAD_BYTES) {
        st->tx_errors++;
        return -1;
    }
    uint8_t psdu[PSDU_MAX_BYTES];
    memcpy(psdu, payload, payload_len);
    uint32_t crc = ofdm_ieee_crc32(payload, payload_len);
    psdu[payload_len + 0U] = (uint8_t)(crc & 0xFFU);
    psdu[payload_len + 1U] = (uint8_t)((crc >> 8) & 0xFFU);
    psdu[payload_len + 2U] = (uint8_t)((crc >> 16) & 0xFFU);
    psdu[payload_len + 3U] = (uint8_t)((crc >> 24) & 0xFFU);
    return tx_send_psdu(cfg, mmio32, is_mmio_file, psdu, payload_len + 4U, payload_len, st);
}

static int run_bench_mode(const tx_cfg_t *cfg,
                          volatile uint32_t *mmio32,
                          int is_mmio_file,
                          tx_stats_t *st) {
    uint8_t payload[PSDU_MAX_PAYLOAD_BYTES];
    uint32_t plen = cfg->bench_len;

    for (uint64_t idx = 0; idx < cfg->bench_frames && !g_stop; idx++) {
        memset(payload, 0, plen);
        if (plen >= 16U) {
            int n = snprintf((char *)payload, plen, "BENCH:%06" PRIu64 ":", idx);
            uint32_t start = (n > 0 && (uint32_t)n < plen) ? (uint32_t)n : plen;
            for (uint32_t k = start; k < plen; k++) {
                payload[k] = (uint8_t)((idx + k) & 0xFFU);
            }
        } else {
            for (uint32_t k = 0; k < plen; k++) {
                payload[k] = (uint8_t)(((idx >> ((k % 4U) * 8U)) + k) & 0xFFU);
            }
        }
        if (tx_send_payload_with_fcs(cfg, mmio32, is_mmio_file, payload, plen, st) != 0) {
            return -1;
        }
    }
    return 0;
}

static int run_udp_mode(const tx_cfg_t *cfg,
                        volatile uint32_t *mmio32,
                        int is_mmio_file,
                        int udp_sock,
                        tx_stats_t *st) {
    uint8_t rx_buf[4096];
    struct pollfd pfd;
    pfd.fd = udp_sock;
    pfd.events = POLLIN;

    while (!g_stop) {
        if (cfg->max_packets > 0 && st->udp_rx_packets >= cfg->max_packets) {
            break;
        }
        pfd.revents = 0;
        int rc = poll(&pfd, 1, 50);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (rc == 0) {
            continue;
        }
        if (pfd.revents & POLLIN) {
            ssize_t n = recvfrom(udp_sock, rx_buf, sizeof(rx_buf), 0, NULL, NULL);
            if (n < 0) {
                if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    continue;
                }
                return -1;
            }
            st->udp_rx_packets++;
            if (n < 1 || (uint32_t)n > PSDU_MAX_PAYLOAD_BYTES) {
                st->udp_rx_dropped++;
                continue;
            }
            if (tx_send_payload_with_fcs(cfg, mmio32, is_mmio_file, rx_buf, (uint32_t)n, st) != 0) {
                if (g_stop) {
                    break;
                }
                return -1;
            }
        }
    }
    return 0;
}

static const char *path_basename_ptr(const char *path) {
    const char *slash = strrchr(path, '/');
    return (slash != NULL) ? (slash + 1) : path;
}

static int run_file_mode(const tx_cfg_t *cfg,
                         volatile uint32_t *mmio32,
                         int is_mmio_file,
                         tx_stats_t *st) {
    int fd = open(cfg->send_file, O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "error: open('%s') failed: %s\n", cfg->send_file, strerror(errno));
        return -1;
    }

    struct stat fst;
    if (fstat(fd, &fst) != 0 || !S_ISREG(fst.st_mode)) {
        fprintf(stderr, "error: '%s' is not a regular file\n", cfg->send_file);
        close(fd);
        return -1;
    }
    if (fst.st_size < 0 || (uint64_t)fst.st_size > OFTA_MAX_FILE_BYTES) {
        fprintf(stderr, "error: '%s' size exceeds limit (%u bytes)\n",
                cfg->send_file, OFTA_MAX_FILE_BYTES);
        close(fd);
        return -1;
    }

    uint32_t total_bytes = (uint32_t)fst.st_size;
    size_t alloc_sz = (total_bytes > 0U) ? (size_t)total_bytes : 1U;
    uint8_t *file_buf = (uint8_t *)malloc(alloc_sz);
    if (file_buf == NULL) {
        fprintf(stderr, "error: out of memory reading '%s'\n", cfg->send_file);
        close(fd);
        return -1;
    }

    size_t off = 0;
    while (off < (size_t)total_bytes) {
        ssize_t rd = read(fd, file_buf + off, (size_t)total_bytes - off);
        if (rd < 0) {
            if (errno == EINTR) {
                continue;
            }
            fprintf(stderr, "error: read('%s') failed: %s\n", cfg->send_file, strerror(errno));
            free(file_buf);
            close(fd);
            return -1;
        }
        if (rd == 0) {
            break;
        }
        off += (size_t)rd;
    }
    close(fd);

    if (off != (size_t)total_bytes) {
        fprintf(stderr, "error: short read on '%s'\n", cfg->send_file);
        free(file_buf);
        return -1;
    }

    uint8_t digest[32];
    ofdm_sha256_compute(file_buf, total_bytes, digest);
    sha256_to_hex(digest, st->ofta_sha256_hex);
    st->has_ofta_sha256 = 1;

    const char *base_name = path_basename_ptr(cfg->send_file);
    size_t name_len = strlen(base_name);
    if (name_len > OFTA_MAX_CHUNK - 32U) {
        name_len = OFTA_MAX_CHUNK - 32U;
    }

    uint32_t total_chunks = (total_bytes == 0U)
        ? 1U
        : ((total_bytes + OFTA_MAX_CHUNK - 1U) / OFTA_MAX_CHUNK);
    uint16_t sess_id = cfg->has_session_id
        ? cfg->session_id
        : (uint16_t)(((uint32_t)time(NULL) ^ (uint32_t)getpid()) & 0xFFFFU);

    st->ofta_session_id = sess_id;
    st->ofta_file_bytes = total_bytes;
    st->ofta_total_chunks = total_chunks;

    uint8_t meta_payload[OFTA_FIXED_PAYLOAD_LEN];
    memset(meta_payload, 0, sizeof(meta_payload));
    uint16_t meta_body_len = (uint16_t)(32U + name_len);
    ofta_pack_header(meta_payload, OFTA_PKT_META, sess_id, total_bytes, total_chunks, 0U, meta_body_len);
    memcpy(meta_payload + OFTA_HDR_BYTES, digest, 32U);
    if (name_len > 0U) {
        memcpy(meta_payload + OFTA_HDR_BYTES + 32U, base_name, name_len);
    }

    uint8_t data_payload[OFTA_FIXED_PAYLOAD_LEN];
    uint8_t beacon_payload[OFTA_HDR_BYTES];
    ofta_pack_header(beacon_payload, OFTA_PKT_BEACON, sess_id, total_bytes, total_chunks, total_chunks, 0U);

    int rc = 0;
    for (uint32_t rnd = 0; rnd < cfg->repeats && !g_stop; rnd++) {
        for (int m = 0; m < 2 && !g_stop; m++) {
            if (tx_send_payload_with_fcs(cfg, mmio32, is_mmio_file, meta_payload, OFTA_FIXED_PAYLOAD_LEN, st) != 0) {
                rc = -1;
                break;
            }
            st->ofta_meta_tx++;
        }
        if (rc != 0) {
            break;
        }

        for (uint32_t idx = 0; idx < total_chunks && !g_stop; idx++) {
            uint32_t chunk_off = idx * OFTA_MAX_CHUNK;
            uint32_t rem = (chunk_off < total_bytes) ? (total_bytes - chunk_off) : 0U;
            uint16_t chunk_len = (rem > OFTA_MAX_CHUNK) ? (uint16_t)OFTA_MAX_CHUNK : (uint16_t)rem;

            memset(data_payload, 0, sizeof(data_payload));
            ofta_pack_header(data_payload, OFTA_PKT_DATA, sess_id, total_bytes, total_chunks, idx, chunk_len);
            if (chunk_len > 0U) {
                memcpy(data_payload + OFTA_HDR_BYTES, file_buf + chunk_off, chunk_len);
            }
            if (tx_send_payload_with_fcs(cfg, mmio32, is_mmio_file, data_payload, OFTA_FIXED_PAYLOAD_LEN, st) != 0) {
                rc = -1;
                break;
            }
            st->ofta_data_tx++;
        }
        if (rc != 0) {
            break;
        }

        for (uint32_t b = 0; b < cfg->eof_beacons && !g_stop; b++) {
            if (tx_send_payload_with_fcs(cfg, mmio32, is_mmio_file, beacon_payload, OFTA_HDR_BYTES, st) != 0) {
                rc = -1;
                break;
            }
            st->ofta_beacons_tx++;
        }
        if (rc != 0) {
            break;
        }
    }

    free(file_buf);
    return rc;
}

static uint32_t read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) |
           ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) |
           (uint32_t)p[3];
}

static void write_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)((v >> 8) & 0xFFU);
    p[1] = (uint8_t)(v & 0xFFU);
}

static void write_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFFU);
    p[1] = (uint8_t)((v >> 16) & 0xFFU);
    p[2] = (uint8_t)((v >> 8) & 0xFFU);
    p[3] = (uint8_t)(v & 0xFFU);
}

static int run_olrv_loop_mode(const tx_cfg_t *cfg,
                              volatile uint32_t *mmio32,
                              int is_mmio_file,
                              tx_stats_t *st) {
    int fd = open(cfg->loop_olrv_file, O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "error: open('%s') failed: %s\n", cfg->loop_olrv_file, strerror(errno));
        return -1;
    }

    struct stat fst;
    if (fstat(fd, &fst) != 0 || !S_ISREG(fst.st_mode)) {
        fprintf(stderr, "error: '%s' is not a regular file\n", cfg->loop_olrv_file);
        close(fd);
        return -1;
    }
    if (fst.st_size < (off_t)OLRV_PAYLOAD_LEN ||
        (uint64_t)fst.st_size > OLRV_MAX_LOOP_FILE_BYTES ||
        ((uint64_t)fst.st_size % OLRV_PAYLOAD_LEN) != 0ULL) {
        fprintf(stderr, "error: '%s' size must be a positive multiple of %u bytes (<= %u)\n",
                cfg->loop_olrv_file, OLRV_PAYLOAD_LEN, OLRV_MAX_LOOP_FILE_BYTES);
        close(fd);
        return -1;
    }

    size_t total_bytes = (size_t)fst.st_size;
    size_t n_pkts = total_bytes / OLRV_PAYLOAD_LEN;
    uint8_t *buf = (uint8_t *)malloc(total_bytes);
    if (buf == NULL) {
        fprintf(stderr, "error: out of memory reading '%s'\n", cfg->loop_olrv_file);
        close(fd);
        return -1;
    }

    size_t off = 0;
    while (off < total_bytes) {
        ssize_t rd = read(fd, buf + off, total_bytes - off);
        if (rd < 0) {
            if (errno == EINTR) {
                continue;
            }
            fprintf(stderr, "error: read('%s') failed: %s\n", cfg->loop_olrv_file, strerror(errno));
            free(buf);
            close(fd);
            return -1;
        }
        if (rd == 0) {
            break;
        }
        off += (size_t)rd;
    }
    close(fd);

    if (off != total_bytes) {
        fprintf(stderr, "error: short read on '%s'\n", cfg->loop_olrv_file);
        free(buf);
        return -1;
    }

    uint32_t min_bseq = 0xFFFFFFFFU;
    uint32_t max_bseq = 0U;
    for (size_t i = 0; i < n_pkts; i++) {
        const uint8_t *p = buf + i * OLRV_PAYLOAD_LEN;
        if (p[0] != 0x4FU || p[1] != 0x4CU || p[2] != 0x52U || p[3] != 0x56U) {
            fprintf(stderr, "error: '%s' packet %zu missing OLRV magic\n", cfg->loop_olrv_file, i);
            free(buf);
            return -1;
        }
        uint32_t bseq = read_be32(p + 8);
        if (bseq < min_bseq) {
            min_bseq = bseq;
        }
        if (bseq > max_bseq) {
            max_bseq = bseq;
        }
    }

    uint64_t block_span = (uint64_t)(max_bseq - min_bseq) + 1ULL;
    uint16_t sess_id = cfg->has_session_id
        ? cfg->session_id
        : (uint16_t)(((uint32_t)time(NULL) ^ (uint32_t)getpid() ^ 0xA55AU) & 0xFFFFU);
    if (sess_id == 0U && !cfg->has_session_id) {
        sess_id = 1U;
    }

    int rc = 0;
    uint8_t pkt[OLRV_PAYLOAD_LEN];
    for (uint64_t pass = 0; !g_stop; pass++) {
        int limit_hit = 0;
        for (size_t idx = 0; idx < n_pkts && !g_stop; idx++) {
            if (cfg->max_packets > 0ULL && st->packets_tx >= cfg->max_packets) {
                limit_hit = 1;
                break;
            }
            memcpy(pkt, buf + idx * OLRV_PAYLOAD_LEN, OLRV_PAYLOAD_LEN);
            uint32_t orig_bseq = read_be32(pkt + 8);
            uint32_t new_bseq = (uint32_t)(((uint64_t)(orig_bseq - min_bseq) + pass * block_span) & 0xFFFFFFFFULL);
            write_be16(pkt + 6, sess_id);
            write_be32(pkt + 8, new_bseq);
            if (tx_send_payload_with_fcs(cfg, mmio32, is_mmio_file, pkt, OLRV_PAYLOAD_LEN, st) != 0) {
                if (!g_stop) {
                    rc = -1;
                }
                break;
            }
        }
        if (rc != 0 || limit_hit) {
            break;
        }
    }

    free(buf);
    return rc;
}

static const char *mode_name(int mode) {
    switch (mode) {
        case TX_MODE_BENCH:     return "bench";
        case TX_MODE_UDP:       return "udp";
        case TX_MODE_FILE:      return "file";
        case TX_MODE_OLRV_LOOP: return "olrv_loop";
        default:                return "idle";
    }
}

static void print_json_status(const tx_cfg_t *cfg, const tx_stats_t *st) {
    printf("{");
    printf("\"magic_id\":\"0x%08" PRIX32 "\",", st->magic_id);
    printf("\"version\":\"0x%08" PRIX32 "\",", st->version);
    printf("\"mode\":\"%s\",", mode_name(cfg->mode));
    printf("\"rate_mbps\":%d,", cfg->rate_mbps);
    printf("\"rate_code\":%" PRIu32 ",", cfg->rate_code);
    printf("\"gain_q10\":%" PRIu32 ",", cfg->gain_q10);
    printf("\"gap_smp\":%" PRIu32 ",", cfg->gap_smp);
    printf("\"gap_us\":%u,", cfg->gap_us);
    printf("\"scram_seed\":%" PRIu32 ",", cfg->scram_seed);
    printf("\"tx_phy_en_on_exit\":%s,", st->tx_phy_en_on_exit ? "true" : "false");
    printf("\"packets_tx\":%" PRIu64 ",", st->packets_tx);
    printf("\"bytes_tx\":%" PRIu64 ",", st->bytes_tx);
    printf("\"payload_bytes_tx\":%" PRIu64 ",", st->payload_bytes_tx);
    printf("\"udp_rx_packets\":%" PRIu64 ",", st->udp_rx_packets);
    printf("\"udp_rx_dropped\":%" PRIu64 ",", st->udp_rx_dropped);
    printf("\"ofta_meta_tx\":%" PRIu64 ",", st->ofta_meta_tx);
    printf("\"ofta_data_tx\":%" PRIu64 ",", st->ofta_data_tx);
    printf("\"ofta_beacons_tx\":%" PRIu64 ",", st->ofta_beacons_tx);
    printf("\"ofta_session_id\":%u,", (unsigned int)st->ofta_session_id);
    printf("\"ofta_file_bytes\":%" PRIu32 ",", st->ofta_file_bytes);
    printf("\"ofta_total_chunks\":%" PRIu32 ",", st->ofta_total_chunks);
    if (st->has_ofta_sha256) {
        printf("\"ofta_sha256\":\"%s\",", st->ofta_sha256_hex);
    } else {
        printf("\"ofta_sha256\":null,");
    }
    printf("\"tx_errors\":%" PRIu64 ",", st->tx_errors);
    printf("\"tx_status_raw\":\"0x%08" PRIX32 "\",", st->tx_status_raw);
    printf("\"tx_busy\":%s,", st->tx_busy ? "true" : "false");
    printf("\"tx_fifo_afull\":%s,", st->tx_fifo_afull ? "true" : "false");
    printf("\"tx_pkt_done_cnt\":%" PRIu32, st->tx_pkt_done_cnt);
    printf("}\n");
    fflush(stdout);
}

static void print_usage(const char *prog) {
    fprintf(stderr,
            "Usage: %s [options]\n"
            "  --alamouti              Require dual TX image 0x00060004 (rates 6..54)\n"
            "  --mmio-file <path>      Use 4 KiB backing file instead of /dev/mem\n"
            "  --phys-addr <hex>       Physical base address for /dev/mem (default 0x43C00000)\n"
            "  --rate <6..54|72>       OFDM data rate in Mbps (default 24)\n"
            "  --gain-q10 <N>          TX digital gain Q2.10 (0..4095, default 1024)\n"
            "  --gap-smp <N>           HW inter-frame gap in samples (64..4095, default 512)\n"
            "  --gap-us <N>            Software inter-frame sleep in microseconds (default 0)\n"
            "  --scram-seed <N>        7-bit TX scrambler seed (1..127, default 93)\n"
            "  --tx-phy-en             Keep tx_phy_en=1 on exit (default restores tx_phy_en=0)\n"
            "  --bench-frames <N>      Transmit N numbered test PSDUs with IEEE CRC-32 FCS\n"
            "  --bench-len <N>         Payload bytes per bench frame before FCS (1..2040, default 64)\n"
            "  --udp-listen <port>     Listen on UDP <port> or <ip:port> and transmit payloads (1..2040 B)\n"
            "  --max-packets <N>       Stop --udp-listen after N UDP packets (0 = until signal)\n"
            "  --send-file <path>      Transmit file using OFTA META+DATA carousel + EOF beacons\n"
            "  --loop-olrv <path>      Loop pre-encoded 1148 B OLRV video packets infinitely\n"
            "  --repeats <N>           OFTA carousel rounds for --send-file (default 1)\n"
            "  --eof-beacons <N>       OFTA EOF beacons per round (default 2)\n"
            "  --session-id <N>        Optional 16-bit OFTA session ID (0..65535)\n"
            "  -h, --help              Show this help\n",
            prog);
}

int main(int argc, char **argv) {
    tx_cfg_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.phys_addr = OFDM_DEFAULT_PHYS_ADDR;
    cfg.mode = TX_MODE_IDLE;
    cfg.rate_mbps = 24;
    cfg.rate_code = 0x9U;
    cfg.gain_q10 = 1024U;
    cfg.gap_smp = 512U;
    cfg.gap_us = 0U;
    cfg.scram_seed = 0x5DU;
    cfg.bench_len = 64U;
    cfg.repeats = 1U;
    cfg.eof_beacons = 2U;

    int mode_count = 0;
    int alamouti = 0;

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "-h") == 0 || strcmp(a, "--help") == 0) {
            print_usage(argv[0]);
            return 0;
        } else if (strcmp(a, "--alamouti") == 0) {
            alamouti = 1;
        } else if (strcmp(a, "--mmio-file") == 0 && i + 1 < argc) {
            cfg.mmio_file = argv[++i];
        } else if (strcmp(a, "--phys-addr") == 0 && i + 1 < argc) {
            if (parse_u64(argv[++i], 0, &cfg.phys_addr) != 0) {
                fprintf(stderr, "error: invalid --phys-addr\n");
                return 2;
            }
        } else if (strcmp(a, "--rate") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 10, &val) != 0 || val > 1000ULL ||
                mbps_to_rate_code((int)val, &cfg.rate_code) != 0) {
                fprintf(stderr, "error: invalid --rate (supported: 6,9,12,18,24,36,48,54,72)\n");
                return 2;
            }
            cfg.rate_mbps = (int)val;
        } else if (strcmp(a, "--gain-q10") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 0, &val) != 0 || val > 4095ULL) {
                fprintf(stderr, "error: invalid --gain-q10 (0..4095)\n");
                return 2;
            }
            cfg.gain_q10 = (uint32_t)val;
        } else if (strcmp(a, "--gap-smp") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 0, &val) != 0 || val < 64ULL || val > 4095ULL) {
                fprintf(stderr, "error: invalid --gap-smp (64..4095)\n");
                return 2;
            }
            cfg.gap_smp = (uint32_t)val;
        } else if (strcmp(a, "--gap-us") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 10, &val) != 0 || val > 10000000ULL) {
                fprintf(stderr, "error: invalid --gap-us\n");
                return 2;
            }
            cfg.gap_us = (unsigned int)val;
        } else if (strcmp(a, "--scram-seed") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 0, &val) != 0 || val < 1ULL || val > 127ULL) {
                fprintf(stderr, "error: invalid --scram-seed (1..127)\n");
                return 2;
            }
            cfg.scram_seed = (uint32_t)val;
        } else if (strcmp(a, "--tx-phy-en") == 0 || strcmp(a, "--keep-tx-phy-en") == 0) {
            cfg.keep_tx_phy_en = 1;
        } else if (strcmp(a, "--bench-frames") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 10, &val) != 0 || val == 0ULL || val > 1000000ULL) {
                fprintf(stderr, "error: invalid --bench-frames\n");
                return 2;
            }
            cfg.mode = TX_MODE_BENCH;
            cfg.bench_frames = val;
            mode_count++;
        } else if (strcmp(a, "--bench-len") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 10, &val) != 0 || val < 1ULL || val > PSDU_MAX_PAYLOAD_BYTES) {
                fprintf(stderr, "error: invalid --bench-len (1..2040)\n");
                return 2;
            }
            cfg.bench_len = (uint32_t)val;
        } else if (strcmp(a, "--udp-listen") == 0 && i + 1 < argc) {
            cfg.mode = TX_MODE_UDP;
            cfg.udp_listen = argv[++i];
            mode_count++;
        } else if (strcmp(a, "--max-packets") == 0 && i + 1 < argc) {
            if (parse_u64(argv[++i], 10, &cfg.max_packets) != 0) {
                fprintf(stderr, "error: invalid --max-packets\n");
                return 2;
            }
        } else if (strcmp(a, "--send-file") == 0 && i + 1 < argc) {
            cfg.mode = TX_MODE_FILE;
            cfg.send_file = argv[++i];
            mode_count++;
        } else if (strcmp(a, "--loop-olrv") == 0 && i + 1 < argc) {
            cfg.mode = TX_MODE_OLRV_LOOP;
            cfg.loop_olrv_file = argv[++i];
            mode_count++;
        } else if (strcmp(a, "--repeats") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 10, &val) != 0 || val < 1ULL || val > 1000ULL) {
                fprintf(stderr, "error: invalid --repeats (1..1000)\n");
                return 2;
            }
            cfg.repeats = (uint32_t)val;
        } else if (strcmp(a, "--eof-beacons") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 10, &val) != 0 || val > 64ULL) {
                fprintf(stderr, "error: invalid --eof-beacons (0..64)\n");
                return 2;
            }
            cfg.eof_beacons = (uint32_t)val;
        } else if (strcmp(a, "--session-id") == 0 && i + 1 < argc) {
            uint64_t val = 0;
            if (parse_u64(argv[++i], 0, &val) != 0 || val > 65535ULL) {
                fprintf(stderr, "error: invalid --session-id (0..65535)\n");
                return 2;
            }
            cfg.has_session_id = 1;
            cfg.session_id = (uint16_t)val;
        } else {
            fprintf(stderr, "error: unknown or incomplete option '%s'\n", a);
            print_usage(argv[0]);
            return 2;
        }
    }

    if (mode_count > 1) {
        fprintf(stderr, "error: specify at most one of --bench-frames, --udp-listen, --send-file, --loop-olrv\n");
        return 2;
    }

    int udp_sock = -1;
    if (cfg.mode == TX_MODE_UDP) {
        struct sockaddr_in listen_addr;
        if (parse_listen_spec(cfg.udp_listen, &listen_addr) != 0) {
            fprintf(stderr, "error: invalid --udp-listen '%s' (expected <port> or <ipv4>:<port>)\n",
                    cfg.udp_listen);
            return 2;
        }
        udp_sock = socket(AF_INET, SOCK_DGRAM, 0);
        if (udp_sock < 0) {
            fprintf(stderr, "error: socket() failed: %s\n", strerror(errno));
            return 1;
        }
        int reuse = 1;
        (void)setsockopt(udp_sock, SOL_SOCKET, SO_REUSEADDR, &reuse, (socklen_t)sizeof(reuse));
        int rcvbuf = 1048576;
        (void)setsockopt(udp_sock, SOL_SOCKET, SO_RCVBUF, &rcvbuf, (socklen_t)sizeof(rcvbuf));
        if (bind(udp_sock, (const struct sockaddr *)&listen_addr, (socklen_t)sizeof(listen_addr)) != 0) {
            fprintf(stderr, "error: bind() failed: %s\n", strerror(errno));
            close(udp_sock);
            return 1;
        }
    }

    mmio_map_t mmio;
    tx_stats_t stats;
    memset(&stats, 0, sizeof(stats));
    if (mmio_open_map(cfg.mmio_file, cfg.phys_addr, OFDM_TX_MIN_VERSION,
                      &mmio, &stats.magic_id, &stats.version) != 0) {
        if (udp_sock >= 0) {
            close(udp_sock);
        }
        return 1;
    }
    if (alamouti && (stats.version != ALAMOUTI_VERSION || cfg.rate_mbps == 72)) {
        fprintf(stderr, "error: --alamouti requires VERSION 0x00060004 and a 6..54 Mbps rate\n");
        mmio_close_unmap(&mmio);
        if (udp_sock >= 0) close(udp_sock);
        return 1;
    }
    if (!alamouti && (stats.version & 0xFFU) != OFDM_PROFILE_SISO) {
        fprintf(stderr,
                "error: hardware TX requires SISO TRX profile 0x%02X (got VERSION 0x%08" PRIX32 ")\n",
                OFDM_PROFILE_SISO, stats.version);
        mmio_close_unmap(&mmio);
        if (udp_sock >= 0) {
            close(udp_sock);
        }
        return 1;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    /* Enable tx_phy_en while active (or when --tx-phy-en was explicitly requested) */
    if (cfg.mode != TX_MODE_IDLE || cfg.keep_tx_phy_en) {
        mmio_write32(mmio.mmio32, REG_OFDM_TX_CTRL, build_tx_ctrl_word(&cfg, 1, 0));
    }

    int run_rc = 0;
    if (cfg.mode == TX_MODE_BENCH) {
        run_rc = run_bench_mode(&cfg, mmio.mmio32, mmio.is_mmio_file, &stats);
    } else if (cfg.mode == TX_MODE_UDP) {
        run_rc = run_udp_mode(&cfg, mmio.mmio32, mmio.is_mmio_file, udp_sock, &stats);
    } else if (cfg.mode == TX_MODE_FILE) {
        run_rc = run_file_mode(&cfg, mmio.mmio32, mmio.is_mmio_file, &stats);
    } else if (cfg.mode == TX_MODE_OLRV_LOOP) {
        run_rc = run_olrv_loop_mode(&cfg, mmio.mmio32, mmio.is_mmio_file, &stats);
    }

    /* Wait briefly for the last frame to drain before restoring tx_phy_en=0 */
    if (stats.packets_tx > 0U) {
        if (alamouti && !mmio.is_mmio_file) {
            // SIGINT stops input. Drain the current frame before disabling
            // the slot, which rejects register changes while transmitting.
            unsigned int i;
            for (i = 0; i < 2000U; ++i) {
                if (!(mmio_read32(mmio.mmio32, REG_OFDM_TX_STATUS) & 1U)) break;
                struct timespec delay = {0, 100000L};
                nanosleep(&delay, NULL);
            }
            if (i == 2000U) run_rc = -1;
        } else {
            (void)wait_tx_ready(mmio.mmio32, mmio.is_mmio_file, mmio.is_mmio_file ? 100U : 2000U, 1);
        }
    }

    stats.tx_phy_en_on_exit = cfg.keep_tx_phy_en ? 1 : 0;
    if (!cfg.keep_tx_phy_en && cfg.mode != TX_MODE_IDLE) {
        mmio_write32(mmio.mmio32, REG_OFDM_TX_CTRL, build_tx_ctrl_word(&cfg, 0, 0));
    } else if (cfg.mode == TX_MODE_IDLE && !cfg.keep_tx_phy_en) {
        uint32_t cur_ctrl = mmio_read32(mmio.mmio32, REG_OFDM_TX_CTRL);
        stats.tx_phy_en_on_exit = (int)(cur_ctrl & 0x1U);
    }

    stats.tx_status_raw = mmio_read32(mmio.mmio32, REG_OFDM_TX_STATUS);
    if (alamouti && (stats.tx_status_raw & 0xCU)) {
        fprintf(stderr, "error: dual TX underrun or rejected register write\n");
        run_rc = -1;
    }
    stats.tx_busy = (int)(stats.tx_status_raw & 0x1U);
    stats.tx_fifo_afull = (int)((stats.tx_status_raw >> 1) & 0x1U);
    stats.tx_pkt_done_cnt = (stats.tx_status_raw >> 16) & 0xFFFFU;

    print_json_status(&cfg, &stats);

    mmio_close_unmap(&mmio);
    if (udp_sock >= 0) {
        close(udp_sock);
    }
    return (run_rc == 0) ? 0 : 1;
}
