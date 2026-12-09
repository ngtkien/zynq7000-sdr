#define _POSIX_C_SOURCE 200809L

#include "ofdm_standalone_common.h"

#include <math.h>
#include <netinet/tcp.h>
#include <poll.h>

/*
 * Standalone Cortex-A9 PS+PL OFDM RX mailbox daemon for PlutoSky 7020
 * (user_slot_ofdm_phy / user_slot_ofdm_trx_siso @ 0x43C0_0000, 4 KiB window).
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
 *          [27:24] cur_rate_code (0x5 = 72 Mbps 256-QAM)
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

static volatile sig_atomic_t g_stop = 0;

static void handle_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

typedef struct {
    const char *mmio_file;
    const char *udp_dest;
    const char *tcp_listen;
    const char *out_dir;
    const char *reassemble_dir;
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
    uint64_t tcp_sent;
    uint64_t tcp_errors;
    uint64_t files_written;
    uint64_t file_errors;
    uint64_t files_reassembled;
    uint64_t sha256_fail;
    uint64_t unsafe_filenames_rejected;
    uint64_t ofta_meta_rx;
    uint64_t ofta_data_rx;
    uint64_t ofta_dup_rx;
    uint64_t ofta_beacons_rx;
    char reassembled_file[4096];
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
    int has_mimo;
    uint32_t mimo_ctrl;
    uint32_t rx1_pwr_avg;
    uint32_t mimo_snr_raw;
    uint32_t mrc_gain_q8;
    uint32_t ch1_h_pwr_avg;
    double mrc_gain_db;
} daemon_stats_t;

typedef struct {
    int active;
    int done;
    uint16_t session_id;
    uint32_t total_bytes;
    uint32_t total_chunks;
    uint32_t chunks_received;
    int has_expected_sha256;
    uint8_t expected_sha256[32];
    char filename[1200];
    uint8_t *buf;
    size_t buf_size;
    uint8_t *chunk_seen;
} ofta_reasm_t;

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

static int write_file_bytes(const char *path, const uint8_t *buf, size_t len) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
    if (fd < 0) {
        return -1;
    }
    size_t off = 0;
    while (off < len) {
        ssize_t wr = write(fd, buf + off, len - off);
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

static int write_psdu_file(const char *out_dir, uint64_t seq, const uint8_t *buf, uint32_t len) {
    char path[4096];
    int n = snprintf(path, sizeof(path), "%s/pkt_%06" PRIu64 ".bin", out_dir, seq);
    if (n < 0 || (size_t)n >= sizeof(path)) {
        return -1;
    }
    return write_file_bytes(path, buf, (size_t)len);
}

static int is_ascii_space(uint8_t c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f';
}

/*
 * Validate an untrusted META filename and extract a safe basename matching
 * ofdm_file_transfer.py:sanitize_basename (rejecting NUL, empty, '.', '..',
 * any '..' path component or substring, and ASCII control characters).
 */
static int sanitize_basename(const uint8_t *raw, size_t raw_len, char *out, size_t out_cap) {
    if (raw == NULL || raw_len == 0U || out == NULL || out_cap < 2U) {
        return -1;
    }
    for (size_t i = 0; i < raw_len; i++) {
        if (raw[i] == 0U) {
            return -1;
        }
    }

    size_t start = 0U;
    size_t end = raw_len;
    while (start < end && is_ascii_space(raw[start])) {
        start++;
    }
    while (end > start && is_ascii_space(raw[end - 1U])) {
        end--;
    }
    if (start == end) {
        return -1;
    }

    size_t seg_start = start;
    size_t last_start = start;
    for (size_t i = start; i <= end; i++) {
        if (i == end || raw[i] == '/' || raw[i] == '\\') {
            size_t seg_len = i - seg_start;
            if (seg_len == 2U && raw[seg_start] == '.' && raw[seg_start + 1U] == '.') {
                return -1;
            }
            if (i < end) {
                seg_start = i + 1U;
                last_start = seg_start;
            }
        }
    }

    size_t b_start = last_start;
    size_t b_end = end;
    while (b_start < b_end && is_ascii_space(raw[b_start])) {
        b_start++;
    }
    while (b_end > b_start && is_ascii_space(raw[b_end - 1U])) {
        b_end--;
    }

    size_t blen = b_end - b_start;
    if (blen == 0U || blen >= out_cap) {
        return -1;
    }
    if (blen == 1U && raw[b_start] == '.') {
        return -1;
    }
    for (size_t i = b_start; i + 1U < b_end; i++) {
        if (raw[i] == '.' && raw[i + 1U] == '.') {
            return -1;
        }
    }
    for (size_t i = b_start; i < b_end; i++) {
        if (raw[i] < 32U || raw[i] == 127U) {
            return -1;
        }
    }

    memcpy(out, raw + b_start, blen);
    out[blen] = '\0';
    return 0;
}

static void ofta_reasm_free(ofta_reasm_t *r) {
    free(r->buf);
    free(r->chunk_seen);
    memset(r, 0, sizeof(*r));
}

static int ofta_reasm_start(ofta_reasm_t *r,
                            uint16_t session_id,
                            uint32_t total_bytes,
                            uint32_t total_chunks) {
    ofta_reasm_free(r);
    size_t buf_sz = (size_t)total_chunks * (size_t)OFTA_MAX_CHUNK;
    if (buf_sz == 0U) {
        buf_sz = 1U;
    }
    r->buf = (uint8_t *)calloc(1U, buf_sz);
    r->chunk_seen = (uint8_t *)calloc((size_t)total_chunks, 1U);
    if (r->buf == NULL || r->chunk_seen == NULL) {
        ofta_reasm_free(r);
        return -1;
    }
    r->active = 1;
    r->done = 0;
    r->session_id = session_id;
    r->total_bytes = total_bytes;
    r->total_chunks = total_chunks;
    r->buf_size = buf_sz;
    snprintf(r->filename, sizeof(r->filename), "received.bin");
    return 0;
}

static void ofta_reasm_check_complete(ofta_reasm_t *r,
                                      const char *reassemble_dir,
                                      daemon_stats_t *st) {
    if (!r->active || r->done || !r->has_expected_sha256 || r->chunks_received < r->total_chunks) {
        return;
    }

    uint8_t digest[32];
    ofdm_sha256_compute(r->buf, (size_t)r->total_bytes, digest);
    if (memcmp(digest, r->expected_sha256, 32U) == 0) {
        char out_path[4096];
        int n = snprintf(out_path, sizeof(out_path), "%s/%s", reassemble_dir, r->filename);
        if (n > 0 && (size_t)n < sizeof(out_path) &&
            write_file_bytes(out_path, r->buf, (size_t)r->total_bytes) == 0) {
            st->files_reassembled++;
            memcpy(st->reassembled_file, out_path, (size_t)n + 1U);
        } else {
            st->file_errors++;
        }
    } else {
        st->sha256_fail++;
    }
    r->done = 1;
}

static void ofta_reasm_feed(ofta_reasm_t *r,
                            const char *reassemble_dir,
                            const uint8_t *psdu,
                            uint32_t psdu_len,
                            daemon_stats_t *st) {
    if (psdu_len < PSDU_MIN_BYTES) {
        return;
    }
    uint32_t payload_len = psdu_len - 4U;

    if (payload_len == 17U && memcmp(psdu, "OFDM_FLUSH_BEACON", 17U) == 0) {
        st->ofta_beacons_rx++;
        return;
    }
    if (payload_len < OFTA_HDR_BYTES) {
        return;
    }
    if (psdu[0] != (uint8_t)OFTA_MAGIC_0 || psdu[1] != (uint8_t)OFTA_MAGIC_1 ||
        psdu[2] != (uint8_t)OFTA_MAGIC_2 || psdu[3] != (uint8_t)OFTA_MAGIC_3) {
        return;
    }

    uint8_t pkt_type = psdu[4];
    uint16_t sess_id = be16_read(psdu + 6);
    uint32_t total_bytes = be32_read(psdu + 8);
    uint32_t total_chunks = be32_read(psdu + 12);
    uint32_t chunk_idx = be32_read(psdu + 16);
    uint16_t chunk_len = be16_read(psdu + 20);

    if (OFTA_HDR_BYTES + (uint32_t)chunk_len > payload_len) {
        return;
    }

    if (pkt_type == OFTA_PKT_BEACON) {
        st->ofta_beacons_rx++;
        return;
    }
    if (pkt_type != OFTA_PKT_META && pkt_type != OFTA_PKT_DATA) {
        return;
    }
    if (total_chunks == 0U || total_chunks > OFTA_MAX_CHUNKS_LIMIT) {
        return;
    }
    if ((uint64_t)total_bytes > (uint64_t)total_chunks * (uint64_t)OFTA_MAX_CHUNK) {
        return;
    }

    if (!r->active) {
        if (ofta_reasm_start(r, sess_id, total_bytes, total_chunks) != 0) {
            st->file_errors++;
            return;
        }
    } else if (r->session_id != sess_id) {
        if (!r->done) {
            return;
        }
        if (ofta_reasm_start(r, sess_id, total_bytes, total_chunks) != 0) {
            st->file_errors++;
            return;
        }
    } else if (r->done) {
        if (pkt_type == OFTA_PKT_META) {
            st->ofta_meta_rx++;
        } else if (pkt_type == OFTA_PKT_DATA) {
            st->ofta_data_rx++;
            st->ofta_dup_rx++;
        }
        return;
    } else if (r->total_bytes != total_bytes || r->total_chunks != total_chunks) {
        return;
    }

    if (pkt_type == OFTA_PKT_META) {
        st->ofta_meta_rx++;
        if (chunk_len >= 32U) {
            memcpy(r->expected_sha256, psdu + OFTA_HDR_BYTES, 32U);
            r->has_expected_sha256 = 1;
            const uint8_t *raw_name = psdu + OFTA_HDR_BYTES + 32U;
            size_t raw_name_len = (size_t)chunk_len - 32U;
            char safe_name[1200];
            if (sanitize_basename(raw_name, raw_name_len, safe_name, sizeof(safe_name)) == 0) {
                snprintf(r->filename, sizeof(r->filename), "%s", safe_name);
            } else {
                st->unsafe_filenames_rejected++;
            }
        }
    } else {
        st->ofta_data_rx++;
        if (chunk_idx < r->total_chunks && (uint32_t)chunk_len <= OFTA_MAX_CHUNK) {
            if (r->chunk_seen[chunk_idx]) {
                st->ofta_dup_rx++;
            } else {
                size_t off = (size_t)chunk_idx * (size_t)OFTA_MAX_CHUNK;
                if (chunk_len > 0U && off + (size_t)chunk_len <= r->buf_size) {
                    memcpy(r->buf + off, psdu + OFTA_HDR_BYTES, (size_t)chunk_len);
                }
                r->chunk_seen[chunk_idx] = 1U;
                r->chunks_received++;
            }
        }
    }

    ofta_reasm_check_complete(r, reassemble_dir, st);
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

static int tcp_send_framed_psdu(int *client_fd, const uint8_t *buf, uint32_t len) {
    if (*client_fd < 0 || len == 0U || len > 65535U) {
        return -1;
    }
    uint8_t hdr[2];
    hdr[0] = (uint8_t)((len >> 8) & 0xFFU);
    hdr[1] = (uint8_t)(len & 0xFFU);

    uint8_t frame[2U + PSDU_MAX_BYTES];
    frame[0] = hdr[0];
    frame[1] = hdr[1];
    memcpy(frame + 2U, buf, len);
    size_t total = 2U + (size_t)len;
    size_t sent = 0U;

    while (sent < total && !g_stop) {
        ssize_t n = send(*client_fd, frame + sent, total - sent, 0);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd;
            pfd.fd = *client_fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int rc = poll(&pfd, 1, 25);
            if (rc > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) == 0) {
                continue;
            }
        }
        close(*client_fd);
        *client_fd = -1;
        return -1;
    }
    return (sent == total) ? 0 : -1;
}

static void maybe_accept_tcp(int tcp_listen_fd, int *tcp_client_fd) {
    if (tcp_listen_fd < 0 || *tcp_client_fd >= 0) {
        return;
    }
    int cfd = accept(tcp_listen_fd, NULL, NULL);
    if (cfd < 0) {
        return;
    }
    int flags = fcntl(cfd, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(cfd, F_SETFL, flags | O_NONBLOCK);
    }
    int nodelay = 1;
    (void)setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, (socklen_t)sizeof(nodelay));
    *tcp_client_fd = cfd;
}

static int drain_available_slots(const daemon_cfg_t *cfg,
                                 volatile uint32_t *mmio32,
                                 int udp_sock,
                                 const struct sockaddr_in *udp_addr,
                                 int tcp_listen_fd,
                                 int *tcp_client_fd,
                                 ofta_reasm_t *reasm,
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

            maybe_accept_tcp(tcp_listen_fd, tcp_client_fd);
            if (*tcp_client_fd >= 0) {
                if (tcp_send_framed_psdu(tcp_client_fd, psdu_buf, psdu_len) == 0) {
                    st->tcp_sent++;
                } else {
                    st->tcp_errors++;
                }
            }

            if (cfg->out_dir != NULL) {
                if (write_psdu_file(cfg->out_dir, st->packets_ok, psdu_buf, psdu_len) == 0) {
                    st->files_written++;
                } else {
                    st->file_errors++;
                }
            }

            if (cfg->reassemble_dir != NULL) {
                ofta_reasm_feed(reasm, cfg->reassemble_dir, psdu_buf, psdu_len, st);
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
    if ((st->version & 0xFFU) == OFDM_PROFILE_MIMO) {
        st->has_mimo = 1;
        st->mimo_ctrl = mmio_read32(mmio32, REG_OFDM_MIMO_CTRL);
        st->rx1_pwr_avg = mmio_read32(mmio32, REG_OFDM_RX1_PWR);
        st->mimo_snr_raw = mmio_read32(mmio32, REG_OFDM_MIMO_SNR);
        st->mrc_gain_q8 = (st->mimo_snr_raw >> 16) & 0xFFFFU;
        st->ch1_h_pwr_avg = st->mimo_snr_raw & 0xFFFFU;
        st->mrc_gain_db = (st->mrc_gain_q8 > 0U)
                              ? (10.0 * log10((double)st->mrc_gain_q8 / 256.0))
                              : 0.0;
    } else {
        st->has_mimo = 0;
    }
}

static void print_json_status(const daemon_stats_t *st) {
    int sha_ok = (st->files_reassembled > 0ULL && st->sha256_fail == 0ULL) ? 1 : 0;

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
    printf("\"tcp_sent\":%" PRIu64 ",", st->tcp_sent);
    printf("\"tcp_errors\":%" PRIu64 ",", st->tcp_errors);
    printf("\"files_written\":%" PRIu64 ",", st->files_written);
    printf("\"file_errors\":%" PRIu64 ",", st->file_errors);
    printf("\"files_reassembled\":%" PRIu64 ",", st->files_reassembled);
    printf("\"sha256_ok\":%s,", sha_ok ? "true" : "false");
    printf("\"sha256_fail\":%" PRIu64 ",", st->sha256_fail);
    printf("\"unsafe_filenames_rejected\":%" PRIu64 ",", st->unsafe_filenames_rejected);
    printf("\"ofta_meta_rx\":%" PRIu64 ",", st->ofta_meta_rx);
    printf("\"ofta_data_rx\":%" PRIu64 ",", st->ofta_data_rx);
    printf("\"ofta_dup_rx\":%" PRIu64 ",", st->ofta_dup_rx);
    printf("\"ofta_beacons_rx\":%" PRIu64 ",", st->ofta_beacons_rx);
    printf("\"reassembled_file\":");
    if (st->reassembled_file[0] != '\0') {
        print_json_escaped(st->reassembled_file);
    } else {
        printf("null");
    }
    printf(",");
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
        printf("},");
    } else {
        printf("\"sfo\":null,");
    }
    if (st->has_mimo) {
        printf("\"mimo\":{");
        printf("\"mimo_ctrl\":\"0x%08" PRIX32 "\",", st->mimo_ctrl);
        printf("\"rx1_pwr_avg\":%" PRIu32 ",", st->rx1_pwr_avg);
        printf("\"snr_raw\":\"0x%08" PRIX32 "\",", st->mimo_snr_raw);
        printf("\"mrc_gain_q8\":%" PRIu32 ",", st->mrc_gain_q8);
        printf("\"mrc_gain_db\":%.4f,", st->mrc_gain_db);
        printf("\"ch1_h_pwr_avg\":%" PRIu32, st->ch1_h_pwr_avg);
        printf("}");
    } else {
        printf("\"mimo\":null");
    }
    printf("}\n");
    fflush(stdout);
}

static void print_usage(const char *prog) {
    fprintf(stderr,
            "Usage: %s [options]\n"
            "  --mmio-file <path>      Use 4 KiB backing file instead of /dev/mem\n"
            "  --phys-addr <hex>       Physical base address for /dev/mem (default 0x43C00000)\n"
            "  --udp-dest <ip:port>    Forward validated PSDUs via UDP datagram\n"
            "  --tcp-listen <[ip:]port> Listen for outbound TCP client and stream uint16_be + PSDU frames\n"
            "  --out-dir <dir>         Write validated PSDUs to <dir>/pkt_XXXXXX.bin\n"
            "  --reassemble-dir <dir>  Reassemble OFTA files, verify SHA-256, write safe basename\n"
            "  --once                  Run a single poll cycle and exit\n"
            "  --max-polls <N>         Stop after N poll cycles (0 = until SIGINT/SIGTERM)\n"
            "  --poll-us <us>          Poll interval in microseconds when idle (default 500)\n"
            "  -h, --help              Show this help\n",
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
        } else if (strcmp(a, "--tcp-listen") == 0 && i + 1 < argc) {
            cfg.tcp_listen = argv[++i];
        } else if (strcmp(a, "--out-dir") == 0 && i + 1 < argc) {
            cfg.out_dir = argv[++i];
        } else if (strcmp(a, "--reassemble-dir") == 0 && i + 1 < argc) {
            cfg.reassemble_dir = argv[++i];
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

    signal(SIGPIPE, SIG_IGN);

    int tcp_listen_fd = -1;
    int tcp_client_fd = -1;
    if (cfg.tcp_listen != NULL) {
        struct sockaddr_in tcp_addr;
        if (parse_listen_spec(cfg.tcp_listen, &tcp_addr) != 0) {
            fprintf(stderr, "error: invalid --tcp-listen '%s' (expected <port> or <ipv4>:<port>)\n",
                    cfg.tcp_listen);
            if (udp_sock >= 0) close(udp_sock);
            return 2;
        }
        tcp_listen_fd = socket(AF_INET, SOCK_STREAM, 0);
        if (tcp_listen_fd < 0) {
            fprintf(stderr, "error: tcp socket() failed: %s\n", strerror(errno));
            if (udp_sock >= 0) close(udp_sock);
            return 1;
        }
        int reuse = 1;
        (void)setsockopt(tcp_listen_fd, SOL_SOCKET, SO_REUSEADDR, &reuse, (socklen_t)sizeof(reuse));
        int flags = fcntl(tcp_listen_fd, F_GETFL, 0);
        if (flags >= 0) {
            (void)fcntl(tcp_listen_fd, F_SETFL, flags | O_NONBLOCK);
        }
        if (bind(tcp_listen_fd, (const struct sockaddr *)&tcp_addr, (socklen_t)sizeof(tcp_addr)) != 0 ||
            listen(tcp_listen_fd, 4) != 0) {
            fprintf(stderr, "error: tcp bind/listen() failed: %s\n", strerror(errno));
            close(tcp_listen_fd);
            if (udp_sock >= 0) close(udp_sock);
            return 1;
        }
    }

    if (cfg.out_dir != NULL) {
        if (ensure_out_dir(cfg.out_dir) != 0) {
            fprintf(stderr, "error: cannot access/create --out-dir '%s': %s\n",
                    cfg.out_dir, strerror(errno));
            if (tcp_listen_fd >= 0) close(tcp_listen_fd);
            if (udp_sock >= 0) close(udp_sock);
            return 1;
        }
    }

    if (cfg.reassemble_dir != NULL) {
        if (ensure_out_dir(cfg.reassemble_dir) != 0) {
            fprintf(stderr, "error: cannot access/create --reassemble-dir '%s': %s\n",
                    cfg.reassemble_dir, strerror(errno));
            if (tcp_listen_fd >= 0) close(tcp_listen_fd);
            if (udp_sock >= 0) close(udp_sock);
            return 1;
        }
    }

    mmio_map_t mmio;
    daemon_stats_t stats;
    memset(&stats, 0, sizeof(stats));
    if (mmio_open_map(cfg.mmio_file, cfg.phys_addr, OFDM_MIN_VERSION,
                      &mmio, &stats.magic_id, &stats.version) != 0) {
        if (tcp_listen_fd >= 0) close(tcp_listen_fd);
        if (udp_sock >= 0) close(udp_sock);
        return 1;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    ofta_reasm_t reasm;
    memset(&reasm, 0, sizeof(reasm));

    while (!g_stop) {
        maybe_accept_tcp(tcp_listen_fd, &tcp_client_fd);
        int processed = drain_available_slots(&cfg, mmio.mmio32, udp_sock, &udp_addr,
                                              tcp_listen_fd, &tcp_client_fd,
                                              &reasm, &stats, mmio.is_mmio_file);
        stats.polls++;

        if (cfg.max_polls > 0 && stats.polls >= cfg.max_polls) {
            break;
        }
        if (!g_stop && (mmio.is_mmio_file || processed == 0)) {
            sleep_us_interruptible(cfg.poll_us, &g_stop);
        }
    }

    snapshot_telemetry(mmio.mmio32, &stats);
    print_json_status(&stats);

    ofta_reasm_free(&reasm);
    mmio_close_unmap(&mmio);
    if (tcp_client_fd >= 0) {
        close(tcp_client_fd);
    }
    if (tcp_listen_fd >= 0) {
        close(tcp_listen_fd);
    }
    if (udp_sock >= 0) {
        close(udp_sock);
    }
    return 0;
}
