#ifndef OFDM_STANDALONE_COMMON_H
#define OFDM_STANDALONE_COMMON_H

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
 * Shared register map, IEEE CRC-32 FCS, minimal SHA-256, and OFTA wire
 * protocol definitions for PlutoSky 7020 standalone OFDM PS+PL daemons.
 */

#define OFDM_DEFAULT_PHYS_ADDR     0x43C00000UL
#define OFDM_MMIO_WINDOW_BYTES     4096U
#define OFDM_MAGIC_EXPECTED        0x44464531U
#define OFDM_MIN_VERSION           0x00040002U
#define OFDM_SFO_MIN_VERSION       0x00040202U
#define OFDM_TX_MIN_VERSION        0x00050002U

#define OFDM_PROFILE_DFE           0x01U
#define OFDM_PROFILE_SISO          0x02U
#define OFDM_PROFILE_MIMO          0x03U

#define REG_MAGIC_ID               0x00U
#define REG_VERSION                0x04U
#define REG_OFDM_LSIG_CNT          0x74U
#define REG_OFDM_FCS_OK_CNT        0x78U
#define REG_OFDM_FCS_BAD_CNT       0x7CU
#define REG_OFDM_LAST_SIG          0x80U
#define REG_OFDM_PKT_FIFO_STATUS   0x84U
#define REG_OFDM_SFO_STATUS        0x88U
#define REG_OFDM_TX_CTRL           0x90U
#define REG_OFDM_TX_LEN            0x94U
#define REG_OFDM_TX_STATUS         0x98U
#define REG_OFDM_MIMO_CTRL         0xA0U
#define REG_OFDM_RX1_PWR           0xA4U
#define REG_OFDM_MIMO_SNR          0xA8U
#define REG_PKT_MAILBOX_BASE       0x800U

#define PSDU_MIN_BYTES             4U
#define PSDU_MAX_BYTES             2044U
#define PSDU_MAX_PAYLOAD_BYTES     (PSDU_MAX_BYTES - 4U)

/* OFTA file transfer wire protocol (matches ofdm_file_transfer.py) */
#define OFTA_MAGIC_0               'O'
#define OFTA_MAGIC_1               'F'
#define OFTA_MAGIC_2               'T'
#define OFTA_MAGIC_3               'A'
#define OFTA_PKT_DATA              1U
#define OFTA_PKT_META              2U
#define OFTA_PKT_BEACON            3U
#define OFTA_HDR_BYTES             24U
#define OFTA_MAX_CHUNK             1172U
#define OFTA_FIXED_PAYLOAD_LEN     (OFTA_HDR_BYTES + OFTA_MAX_CHUNK)
#define OFTA_MAX_CHUNKS_LIMIT      65536U

typedef struct {
    int is_mmio_file;
    int fd;
    void *map_base;
    size_t map_len;
    volatile uint32_t *mmio32;
} mmio_map_t;

static inline uint32_t mmio_read32(const volatile uint32_t *mmio32, uint32_t byte_off) {
    return mmio32[byte_off >> 2];
}

static inline void mmio_write32(volatile uint32_t *mmio32, uint32_t byte_off, uint32_t val) {
    mmio32[byte_off >> 2] = val;
}

static inline int rate_code_to_mbps(uint32_t rc) {
    switch (rc & 0xFU) {
        case 0xBU: return 6;
        case 0xFU: return 9;
        case 0xAU: return 12;
        case 0xEU: return 18;
        case 0x9U: return 24;
        case 0xDU: return 36;
        case 0x8U: return 48;
        case 0xCU: return 54;
        case 0x5U: return 72;
        default:   return 0;
    }
}

static inline int mbps_to_rate_code(int mbps, uint32_t *rc_out) {
    uint32_t rc;
    switch (mbps) {
        case 6:  rc = 0xBU; break;
        case 9:  rc = 0xFU; break;
        case 12: rc = 0xAU; break;
        case 18: rc = 0xEU; break;
        case 24: rc = 0x9U; break;
        case 36: rc = 0xDU; break;
        case 48: rc = 0x8U; break;
        case 54: rc = 0xCU; break;
        case 72: rc = 0x5U; break;
        default: return -1;
    }
    if (rc_out != NULL) {
        *rc_out = rc;
    }
    return 0;
}

static inline void sleep_us_interruptible(unsigned int us, const volatile sig_atomic_t *stop_flag) {
    if (us == 0U) {
        return;
    }
    struct timespec req;
    req.tv_sec = (time_t)(us / 1000000U);
    req.tv_nsec = (long)((us % 1000000U) * 1000U);
    while (nanosleep(&req, &req) == -1 && errno == EINTR) {
        if (stop_flag != NULL && *stop_flag) {
            break;
        }
    }
}

static inline int parse_u64(const char *s, int base, uint64_t *out) {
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

static inline int parse_listen_spec(const char *spec, struct sockaddr_in *addr_out) {
    memset(addr_out, 0, sizeof(*addr_out));
    addr_out->sin_family = AF_INET;

    const char *colon = strrchr(spec, ':');
    if (colon == NULL) {
        uint64_t port = 0;
        if (parse_u64(spec, 10, &port) != 0 || port == 0ULL || port > 65535ULL) {
            return -1;
        }
        addr_out->sin_addr.s_addr = htonl(INADDR_ANY);
        addr_out->sin_port = htons((uint16_t)port);
        return 0;
    }

    if (colon == spec || colon[1] == '\0') {
        return -1;
    }
    size_t ip_len = (size_t)(colon - spec);
    if (ip_len >= INET_ADDRSTRLEN) {
        return -1;
    }
    char ip_buf[INET_ADDRSTRLEN];
    memcpy(ip_buf, spec, ip_len);
    ip_buf[ip_len] = '\0';

    uint64_t port = 0;
    if (parse_u64(colon + 1, 10, &port) != 0 || port == 0ULL || port > 65535ULL) {
        return -1;
    }
    if (inet_pton(AF_INET, ip_buf, &addr_out->sin_addr) != 1) {
        return -1;
    }
    addr_out->sin_port = htons((uint16_t)port);
    return 0;
}

static inline uint16_t be16_read(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint32_t be32_read(const uint8_t *p) {
    return ((uint32_t)p[0] << 24)
         | ((uint32_t)p[1] << 16)
         | ((uint32_t)p[2] << 8)
         | (uint32_t)p[3];
}

static inline void be16_write(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)((v >> 8) & 0xFFU);
    p[1] = (uint8_t)(v & 0xFFU);
}

static inline void be32_write(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFFU);
    p[1] = (uint8_t)((v >> 16) & 0xFFU);
    p[2] = (uint8_t)((v >> 8) & 0xFFU);
    p[3] = (uint8_t)(v & 0xFFU);
}

static inline void ofta_pack_header(uint8_t *dst,
                                    uint8_t pkt_type,
                                    uint16_t session_id,
                                    uint32_t total_bytes,
                                    uint32_t total_chunks,
                                    uint32_t chunk_idx,
                                    uint16_t chunk_len) {
    dst[0] = (uint8_t)OFTA_MAGIC_0;
    dst[1] = (uint8_t)OFTA_MAGIC_1;
    dst[2] = (uint8_t)OFTA_MAGIC_2;
    dst[3] = (uint8_t)OFTA_MAGIC_3;
    dst[4] = pkt_type;
    dst[5] = 0U;
    be16_write(dst + 6, session_id);
    be32_write(dst + 8, total_bytes);
    be32_write(dst + 12, total_chunks);
    be32_write(dst + 16, chunk_idx);
    be16_write(dst + 20, chunk_len);
    be16_write(dst + 22, 0U);
}

static inline uint32_t ofdm_ieee_crc32(const uint8_t *data, size_t len) {
    uint32_t c = 0xFFFFFFFFU;
    for (size_t i = 0; i < len; i++) {
        c ^= (uint32_t)data[i];
        for (int b = 0; b < 8; b++) {
            c = (c & 1U) ? ((c >> 1) ^ 0xEDB88320U) : (c >> 1);
        }
    }
    return c ^ 0xFFFFFFFFU;
}

typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t buf[64];
    size_t buflen;
} ofdm_sha256_ctx_t;

static inline uint32_t sha256_rotr(uint32_t x, unsigned int n) {
    return (x >> n) | (x << (32U - n));
}

static inline void ofdm_sha256_block(ofdm_sha256_ctx_t *ctx, const uint8_t *p) {
    static const uint32_t k[64] = {
        0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U, 0x3956c25bU, 0x59f111f1U, 0x923f82a4U, 0xab1c5ed5U,
        0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U, 0x72be5d74U, 0x80deb1feU, 0x9bdc06a7U, 0xc19bf174U,
        0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU, 0x2de92c6fU, 0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU,
        0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U, 0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U,
        0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU, 0x53380d13U, 0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U,
        0xa2bfe8a1U, 0xa81a664bU, 0xc24b8b70U, 0xc76c51a3U, 0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U,
        0x19a4c116U, 0x1e376c08U, 0x2748774cU, 0x34b0bcb5U, 0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
        0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U, 0x90befffaU, 0xa4506cebU, 0xbef9a3f7U, 0xc67178f2U
    };
    uint32_t w[64];
    for (int i = 0; i < 16; i++) {
        w[i] = be32_read(p + i * 4);
    }
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = sha256_rotr(w[i - 15], 7U) ^ sha256_rotr(w[i - 15], 18U) ^ (w[i - 15] >> 3);
        uint32_t s1 = sha256_rotr(w[i - 2], 17U) ^ sha256_rotr(w[i - 2], 19U) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }

    uint32_t a = ctx->state[0], b = ctx->state[1], c = ctx->state[2], d = ctx->state[3];
    uint32_t e = ctx->state[4], f = ctx->state[5], g = ctx->state[6], h = ctx->state[7];
    for (int i = 0; i < 64; i++) {
        uint32_t s1 = sha256_rotr(e, 6U) ^ sha256_rotr(e, 11U) ^ sha256_rotr(e, 25U);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + s1 + ch + k[i] + w[i];
        uint32_t s0 = sha256_rotr(a, 2U) ^ sha256_rotr(a, 13U) ^ sha256_rotr(a, 22U);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = s0 + maj;
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static inline void ofdm_sha256_init(ofdm_sha256_ctx_t *ctx) {
    static const uint32_t iv[8] = {
        0x6a09e667U, 0xbb67ae85U, 0x3c6ef372U, 0xa54ff53aU,
        0x510e527fU, 0x9b05688cU, 0x1f83d9abU, 0x5be0cd19U
    };
    memcpy(ctx->state, iv, sizeof(iv));
    ctx->bitlen = 0;
    ctx->buflen = 0;
}

static inline void ofdm_sha256_update(ofdm_sha256_ctx_t *ctx, const uint8_t *data, size_t len) {
    ctx->bitlen += (uint64_t)len * 8ULL;
    while (len > 0) {
        size_t take = 64U - ctx->buflen;
        if (take > len) {
            take = len;
        }
        memcpy(ctx->buf + ctx->buflen, data, take);
        ctx->buflen += take;
        data += take;
        len -= take;
        if (ctx->buflen == 64U) {
            ofdm_sha256_block(ctx, ctx->buf);
            ctx->buflen = 0;
        }
    }
}

static inline void ofdm_sha256_final(ofdm_sha256_ctx_t *ctx, uint8_t out[32]) {
    uint64_t bitlen = ctx->bitlen;
    uint8_t pad = 0x80U;
    ofdm_sha256_update(ctx, &pad, 1U);
    uint8_t zero = 0U;
    while (ctx->buflen != 56U) {
        ofdm_sha256_update(ctx, &zero, 1U);
    }
    be32_write(ctx->buf + 56, (uint32_t)(bitlen >> 32));
    be32_write(ctx->buf + 60, (uint32_t)(bitlen & 0xFFFFFFFFULL));
    ofdm_sha256_block(ctx, ctx->buf);
    for (int i = 0; i < 8; i++) {
        be32_write(out + i * 4, ctx->state[i]);
    }
}

static inline void ofdm_sha256_compute(const uint8_t *data, size_t len, uint8_t out[32]) {
    ofdm_sha256_ctx_t ctx;
    ofdm_sha256_init(&ctx);
    if (len > 0 && data != NULL) {
        ofdm_sha256_update(&ctx, data, len);
    }
    ofdm_sha256_final(&ctx, out);
}

static inline void sha256_to_hex(const uint8_t digest[32], char hex_out[65]) {
    static const char hex[] = "0123456789abcdef";
    for (int i = 0; i < 32; i++) {
        hex_out[i * 2] = hex[(digest[i] >> 4) & 0xFU];
        hex_out[i * 2 + 1] = hex[digest[i] & 0xFU];
    }
    hex_out[64] = '\0';
}

static inline int mmio_open_map(const char *mmio_file,
                                uint64_t phys_addr,
                                uint32_t min_version,
                                mmio_map_t *out,
                                uint32_t *magic_out,
                                uint32_t *version_out) {
    memset(out, 0, sizeof(*out));
    out->fd = -1;
    out->map_base = MAP_FAILED;
    out->is_mmio_file = (mmio_file != NULL);

    off_t page_off = 0;
    if (out->is_mmio_file) {
        out->fd = open(mmio_file, O_RDWR);
        if (out->fd < 0) {
            fprintf(stderr, "error: open('%s') failed: %s\n", mmio_file, strerror(errno));
            return -1;
        }
        struct stat st;
        if (fstat(out->fd, &st) != 0 || st.st_size < (off_t)OFDM_MMIO_WINDOW_BYTES) {
            fprintf(stderr, "error: mmio-file '%s' must be >= %u bytes\n",
                    mmio_file, OFDM_MMIO_WINDOW_BYTES);
            close(out->fd);
            out->fd = -1;
            return -1;
        }
        out->map_len = OFDM_MMIO_WINDOW_BYTES;
        out->map_base = mmap(NULL, out->map_len, PROT_READ | PROT_WRITE, MAP_SHARED, out->fd, 0);
    } else {
        long page_sz = sysconf(_SC_PAGESIZE);
        if (page_sz <= 0) {
            page_sz = 4096L;
        }
        uint64_t page_mask = (uint64_t)page_sz - 1ULL;
        off_t page_base = (off_t)(phys_addr & ~page_mask);
        page_off = (off_t)(phys_addr & page_mask);
        out->map_len = (size_t)page_off + OFDM_MMIO_WINDOW_BYTES;

        out->fd = open("/dev/mem", O_RDWR | O_SYNC);
        if (out->fd < 0) {
            fprintf(stderr, "error: open('/dev/mem') failed: %s\n", strerror(errno));
            return -1;
        }
        out->map_base = mmap(NULL, out->map_len, PROT_READ | PROT_WRITE, MAP_SHARED, out->fd, page_base);
    }

    if (out->map_base == MAP_FAILED) {
        fprintf(stderr, "error: mmap() failed: %s\n", strerror(errno));
        close(out->fd);
        out->fd = -1;
        return -1;
    }

    out->mmio32 = (volatile uint32_t *)(volatile void *)((volatile uint8_t *)out->map_base + page_off);
    uint32_t magic = mmio_read32(out->mmio32, REG_MAGIC_ID);
    uint32_t version = mmio_read32(out->mmio32, REG_VERSION);
    if (magic_out != NULL) {
        *magic_out = magic;
    }
    if (version_out != NULL) {
        *version_out = version;
    }

    if (magic != OFDM_MAGIC_EXPECTED) {
        fprintf(stderr, "error: unexpected MAGIC_ID 0x%08" PRIX32 " (expected 0x%08X)\n",
                magic, OFDM_MAGIC_EXPECTED);
        munmap(out->map_base, out->map_len);
        out->map_base = MAP_FAILED;
        close(out->fd);
        out->fd = -1;
        return -1;
    }
    if (version < min_version) {
        fprintf(stderr, "error: unsupported VERSION 0x%08" PRIX32 " (require >= 0x%08X)\n",
                version, min_version);
        munmap(out->map_base, out->map_len);
        out->map_base = MAP_FAILED;
        close(out->fd);
        out->fd = -1;
        return -1;
    }
    return 0;
}

static inline void mmio_close_unmap(mmio_map_t *m) {
    if (m->map_base != MAP_FAILED) {
        munmap(m->map_base, m->map_len);
        m->map_base = MAP_FAILED;
    }
    if (m->fd >= 0) {
        close(m->fd);
        m->fd = -1;
    }
    m->mmio32 = NULL;
}

static inline void print_json_escaped(const char *s) {
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p != '\0'; p++) {
        unsigned char c = *p;
        if (c == '"') {
            fputs("\\\"", stdout);
        } else if (c == '\\') {
            fputs("\\\\", stdout);
        } else if (c == '\b') {
            fputs("\\b", stdout);
        } else if (c == '\f') {
            fputs("\\f", stdout);
        } else if (c == '\n') {
            fputs("\\n", stdout);
        } else if (c == '\r') {
            fputs("\\r", stdout);
        } else if (c == '\t') {
            fputs("\\t", stdout);
        } else if (c < 32U || c == 127U) {
            printf("\\u%04x", (unsigned int)c);
        } else {
            putchar((int)c);
        }
    }
    putchar('"');
}

#endif /* OFDM_STANDALONE_COMMON_H */
