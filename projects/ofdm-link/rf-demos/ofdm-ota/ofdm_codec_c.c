/*
 * ofdm_codec_c.c — Zero-dependency C99 IEEE 802.11a/g PHY inner codec.
 *
 * Implements fast TX/RX baseband bit-processing for all 8 IEEE 802.11a rates
 * (6, 9, 12, 18, 24, 36, 48, 54 Mbps) plus research 72 Mbps (256-QAM, R=3/4):
 *   - Scrambler / self-synchronizing descrambler (x^7 + x^4 + 1)
 *   - K=7 convolutional encoder (G0=0155, G1=0117, LSB-newest convention)
 *   - Puncturer & depuncturer (R=1/2, 2/3, 3/4)
 *   - Block interleaver & deinterleaver (N_CBPS = 48, 96, 192, 288, 384)
 *   - Gray QAM mapper & CSI-weighted max-log soft-LLR demapper (BPSK..256-QAM)
 *   - 64-state soft-decision Viterbi decoder (terminated & argmax modes)
 *   - Reflected IEEE 802.3 / 802.11 CRC-32 FCS
 */

#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#ifdef __AVX2__
#include <immintrin.h>
#endif

#define MAX_TRELLIS_STEPS 33000
#define MAX_CODED_BITS    (MAX_TRELLIS_STEPS * 2)
#define MAX_DATA_BITS     MAX_TRELLIS_STEPS
#define LLR_MAX           63

static pthread_once_t g_tables_once = PTHREAD_ONCE_INIT;

/* Convolutional encoder lookup: state (0..63), input bit (0..1) */
static uint8_t g_enc_next[64][2];
static uint8_t g_enc_out[64][2][2];

/* Reverse butterfly lookup: for destination ns (0..63), b = ns & 1,
 * s0 = ns >> 1 (reg0 = ns), s1 = (ns >> 1) | 32 (reg1 = ns | 64).
 * Store pair index (0..3) = (g0 << 1) | g1 for s0; s1 is always pair ^ 3. */
static uint8_t g_dec_pair0[64];
static int16_t g_bf_g0[32];
static int16_t g_bf_g1[32];

/* Interleave / deinterleave tables for mod_idx 0..4 (n_bpsc = 1,2,4,6,8) */
static uint16_t g_int_map[5][384];
static uint16_t g_deint_map[5][384];

/* IEEE 802.3 reflected CRC-32 table (poly 0xEDB88320) */
static uint32_t g_crc32_tab[256];

/* GF(256) log/antilog tables (primitive poly 0x11D) for Cauchy MDS erasure FEC */
static uint8_t g_gf_exp[512];
static uint8_t g_gf_log[256];
static uint8_t g_gf_inv[256];

/* 64-pt FFT bit-reversal and twiddle tables + 802.11a subcarrier maps */
static uint8_t g_bitrev64[64];
static float g_tw64_re[32];
static float g_tw64_im[32];

static const int8_t g_sub_bins[52] = {
    38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63,
     1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26
};
static const int8_t g_lts_ref[52] = {
    1,  1, -1, -1,  1,  1, -1,  1, -1,  1,  1,  1,  1,  1,  1, -1, -1,  1,  1, -1,  1, -1,  1,  1,  1,  1,
    1, -1, -1,  1,  1, -1,  1, -1,  1, -1, -1, -1, -1, -1,  1,  1, -1, -1,  1, -1,  1, -1,  1,  1,  1,  1
};
static const int8_t g_data_bins[48] = {
    38, 39, 40, 41, 42, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 58, 59, 60, 61, 62, 63,
     1,  2,  3,  4,  5,  6,  8,  9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 22, 23, 24, 25, 26
};
static const int8_t g_data_sc[48] = {
    -26,-25,-24,-23,-22,-20,-19,-18,-17,-16,-15,-14,-13,-12,-11,-10, -9, -8, -6, -5, -4, -3, -2, -1,
      1,  2,  3,  4,  5,  6,  8,  9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 22, 23, 24, 25, 26
};
static const int8_t g_data_in_sub[48] = {
     0,  1,  2,  3,  4,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 20, 21, 22, 23, 24, 25,
    26, 27, 28, 29, 30, 31, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 47, 48, 49, 50, 51
};
static const int8_t g_pilot_bins[4] = { 43, 57, 7, 21 };
static const int8_t g_pilot_in_sub[4] = { 5, 19, 32, 46 };
static const float g_pilot_base[4] = { 1.0f, 1.0f, 1.0f, -1.0f };
static const int8_t g_polarity[127] = {
    1, 1, 1, 1, -1, -1, -1, 1, -1, -1, -1, -1, 1, 1, -1, 1, -1, -1, 1,
    1, -1, 1, 1, -1, 1, 1, 1, 1, 1, 1, -1, 1, 1, 1, -1, 1, 1, -1, -1, 1,
    1, 1, -1, 1, -1, -1, -1, 1, -1, 1, -1, -1, 1, -1, -1, 1, 1, 1, 1, 1,
    -1, -1, 1, 1, -1, -1, 1, -1, 1, -1, 1, 1, -1, -1, -1, 1, 1, -1, -1,
    -1, -1, 1, -1, -1, 1, -1, 1, 1, 1, 1, -1, 1, -1, 1, -1, 1, -1, -1,
    -1, -1, -1, 1, -1, 1, 1, -1, 1, -1, 1, 1, 1, -1, -1, 1, -1, -1, -1,
    1, 1, 1, -1, -1, -1, -1, -1, -1, -1
};

static uint8_t parity7(uint8_t x) {
    x ^= x >> 4;
    x ^= x >> 2;
    x ^= x >> 1;
    return x & 1u;
}

static void init_tables_impl(void) {

    for (int s = 0; s < 64; ++s) {
        for (int b = 0; b < 2; ++b) {
            uint8_t reg = (uint8_t)(((s << 1) | b) & 0x7F);
            g_enc_next[s][b] = reg & 0x3F;
            g_enc_out[s][b][0] = parity7(reg & 0155u);
            g_enc_out[s][b][1] = parity7(reg & 0117u);
        }
    }

    for (int ns = 0; ns < 64; ++ns) {
        uint8_t reg0 = (uint8_t)ns;
        uint8_t g0 = parity7(reg0 & 0155u);
        uint8_t g1 = parity7(reg0 & 0117u);
        g_dec_pair0[ns] = (uint8_t)((g0 << 1) | g1);
    }
    for (int h = 0; h < 32; ++h) {
        uint8_t reg_e = (uint8_t)(2 * h);
        g_bf_g0[h] = parity7(reg_e & 0155u) ? (int16_t)1 : (int16_t)-1;
        g_bf_g1[h] = parity7(reg_e & 0117u) ? (int16_t)1 : (int16_t)-1;
    }

    const int bpsc_list[5] = {1, 2, 4, 6, 8};
    for (int m = 0; m < 5; ++m) {
        int n_bpsc = bpsc_list[m];
        int n_cbps = 48 * n_bpsc;
        int s = (n_bpsc >= 2) ? (n_bpsc / 2) : 1;
        int n_col = 16;
        int n_row = 3 * n_bpsc;
        for (int k = 0; k < n_cbps; ++k) {
            int i = (n_cbps / n_col) * (k % n_col) + (k / n_col);
            int j = s * (i / s) + (i + n_cbps - (n_col * i) / n_cbps) % s;
            g_int_map[m][k] = (uint16_t)j;
        }
        for (int j = 0; j < n_cbps; ++j) {
            int i = s * (j / s) + (j + (n_col * j) / n_cbps) % s;
            int k = n_col * i - (n_cbps - 1) * (i / n_row);
            g_deint_map[m][j] = (uint16_t)k;
        }
    }

    for (uint32_t i = 0; i < 256; ++i) {
        uint32_t c = i;
        for (int k = 0; k < 8; ++k) {
            c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        }
        g_crc32_tab[i] = c;
    }

    for (int i = 0; i < 64; ++i) {
        int r = 0;
        for (int b = 0; b < 6; ++b) {
            r = (r << 1) | ((i >> b) & 1);
        }
        g_bitrev64[i] = (uint8_t)r;
    }
    for (int k = 0; k < 32; ++k) {
        double ang = -2.0 * 3.14159265358979323846 * (double)k / 64.0;
        g_tw64_re[k] = (float)cos(ang);
        g_tw64_im[k] = (float)sin(ang);
    }

    int x = 1;
    for (int i = 0; i < 255; ++i) {
        g_gf_exp[i] = (uint8_t)x;
        g_gf_exp[i + 255] = (uint8_t)x;
        g_gf_log[x] = (uint8_t)i;
        x <<= 1;
        if (x & 0x100) {
            x ^= 0x11D;
        }
    }
    g_gf_log[0] = 0;
    g_gf_inv[0] = 0;
    for (int i = 1; i < 256; ++i) {
        g_gf_inv[i] = g_gf_exp[255 - g_gf_log[i]];
    }

}

static inline void init_tables(void) {
    pthread_once(&g_tables_once, init_tables_impl);
}

uint32_t ofdm_crc32(const uint8_t *data, int len) {
    init_tables();
    uint32_t c = 0xFFFFFFFFu;
    for (int i = 0; i < len; ++i) {
        c = g_crc32_tab[(c ^ data[i]) & 0xFFu] ^ (c >> 8);
    }
    return c ^ 0xFFFFFFFFu;
}

static int rate_to_params(int rate_mbps, int *n_bpsc, int *n_cbps, int *n_dbps, int *code_rate, int *mod_idx) {
    switch (rate_mbps) {
        case 6:  *n_bpsc = 1; *n_cbps = 48;  *n_dbps = 24;  *code_rate = 0; *mod_idx = 0; return 0;
        case 9:  *n_bpsc = 1; *n_cbps = 48;  *n_dbps = 36;  *code_rate = 2; *mod_idx = 0; return 0;
        case 12: *n_bpsc = 2; *n_cbps = 96;  *n_dbps = 48;  *code_rate = 0; *mod_idx = 1; return 0;
        case 18: *n_bpsc = 2; *n_cbps = 96;  *n_dbps = 72;  *code_rate = 2; *mod_idx = 1; return 0;
        case 24: *n_bpsc = 4; *n_cbps = 192; *n_dbps = 96;  *code_rate = 0; *mod_idx = 2; return 0;
        case 36: *n_bpsc = 4; *n_cbps = 192; *n_dbps = 144; *code_rate = 2; *mod_idx = 2; return 0;
        case 48: *n_bpsc = 6; *n_cbps = 288; *n_dbps = 192; *code_rate = 1; *mod_idx = 3; return 0;
        case 54: *n_bpsc = 6; *n_cbps = 288; *n_dbps = 216; *code_rate = 2; *mod_idx = 3; return 0;
        case 72: *n_bpsc = 8; *n_cbps = 384; *n_dbps = 288; *code_rate = 2; *mod_idx = 4; return 0;
        default: return -1;
    }
}

/*
 * Encode L-SIG (24 bits) into 48 BPSK symbols (+1.0f / -1.0f in out_re[48]).
 * rate_bits4 is the 4-bit RATE field MSB-first as in IEEE 802.11a (e.g. 0b1101 for 6M).
 */
int ofdm_encode_lsig(int rate_mbps, int psdu_len, float *out_re) {
    init_tables();
    int r4 = -1;
    switch (rate_mbps) {
        case 6:  r4 = 0xD; break; /* 1101 */
        case 9:  r4 = 0xF; break; /* 1111 */
        case 12: r4 = 0x5; break; /* 0101 */
        case 18: r4 = 0x7; break; /* 0111 */
        case 24: r4 = 0x9; break; /* 1001 */
        case 36: r4 = 0xB; break; /* 1011 */
        case 48: r4 = 0x1; break; /* 0001 */
        case 54: r4 = 0x3; break; /* 0011 */
        case 72: r4 = 0xA; break; /* 1010 (research 256-QAM MCS8) */
        default: return -1;
    }
    if (psdu_len < 1 || psdu_len > 4095) {
        return -1;
    }

    uint8_t sig[24];
    sig[0] = (uint8_t)((r4 >> 3) & 1);
    sig[1] = (uint8_t)((r4 >> 2) & 1);
    sig[2] = (uint8_t)((r4 >> 1) & 1);
    sig[3] = (uint8_t)(r4 & 1);
    sig[4] = 0;
    int parity = sig[0] ^ sig[1] ^ sig[2] ^ sig[3];
    for (int b = 0; b < 12; ++b) {
        uint8_t bit = (uint8_t)((psdu_len >> b) & 1);
        sig[5 + b] = bit;
        parity ^= bit;
    }
    sig[17] = (uint8_t)(parity & 1);
    for (int i = 18; i < 24; ++i) {
        sig[i] = 0;
    }

    uint8_t state = 0;
    uint8_t coded[48];
    for (int i = 0; i < 24; ++i) {
        uint8_t b = sig[i];
        coded[2 * i] = g_enc_out[state][b][0];
        coded[2 * i + 1] = g_enc_out[state][b][1];
        state = g_enc_next[state][b];
    }

    for (int k = 0; k < 48; ++k) {
        uint8_t bit = coded[k];
        out_re[g_int_map[0][k]] = bit ? 1.0f : -1.0f;
    }
    return 0;
}

/*
 * Encode PSDU bytes (already including 4-byte FCS if desired) into interleaved
 * coded bits and QAM constellation IQ pairs (48 subcarriers per symbol).
 * Returns number of OFDM data symbols (>0), or -1 on error.
 */
int ofdm_encode_psdu(
    const uint8_t *psdu,
    int psdu_len,
    int rate_mbps,
    uint8_t scrambler_seed,
    float *out_re,
    float *out_im,
    int max_syms
) {
    init_tables();
    int n_bpsc, n_cbps, n_dbps, code_rate, mod_idx;
    if (rate_to_params(rate_mbps, &n_bpsc, &n_cbps, &n_dbps, &code_rate, &mod_idx) != 0) {
        return -1;
    }
    if (psdu_len < 1 || psdu_len > 4095) {
        return -1;
    }

    int total_uncoded = 16 + psdu_len * 8 + 6;
    int n_sym = (total_uncoded + n_dbps - 1) / n_dbps;
    if (n_sym > max_syms) {
        return -1;
    }
    int n_bits = n_sym * n_dbps;
    if (n_bits > MAX_DATA_BITS) {
        return -1;
    }
    int total_coded = n_sym * n_cbps;
    if (total_coded > MAX_CODED_BITS) {
        return -1;
    }

    uint8_t *scratch = (uint8_t *)malloc((size_t)n_bits + (size_t)total_coded);
    if (!scratch) {
        return -1;
    }
    uint8_t *uncoded = scratch;
    uint8_t *coded = scratch + n_bits;
    memset(uncoded, 0, (size_t)n_bits);
    for (int k = 0; k < psdu_len; ++k) {
        uint8_t v = psdu[k];
        int base = 16 + k * 8;
        for (int b = 0; b < 8; ++b) {
            uncoded[base + b] = (uint8_t)((v >> b) & 1u);
        }
    }

    /* Scramble with 7-bit LFSR (x^7 + x^4 + 1) */
    uint8_t sr[7];
    for (int i = 0; i < 7; ++i) {
        sr[i] = (uint8_t)((scrambler_seed >> (6 - i)) & 1u);
    }
    for (int i = 0; i < n_bits; ++i) {
        uint8_t fb = sr[6] ^ sr[3];
        uncoded[i] ^= fb;
        for (int j = 6; j > 0; --j) {
            sr[j] = sr[j - 1];
        }
        sr[0] = fb;
    }
    /* Force 6 tail bits to zero after scrambling */
    for (int k = 0; k < 6; ++k) {
        uncoded[16 + psdu_len * 8 + k] = 0;
    }

    /* Convolutional encode + puncture */
    int c_len = 0;
    uint8_t state = 0;
    if (code_rate == 0) {
        /* R = 1/2 */
        for (int i = 0; i < n_bits; ++i) {
            uint8_t b = uncoded[i];
            coded[c_len++] = g_enc_out[state][b][0];
            coded[c_len++] = g_enc_out[state][b][1];
            state = g_enc_next[state][b];
        }
    } else if (code_rate == 1) {
        /* R = 2/3: keep A0, B0, A1 (drop B1) */
        for (int i = 0; i < n_bits; i += 2) {
            uint8_t b0 = uncoded[i];
            coded[c_len++] = g_enc_out[state][b0][0];
            coded[c_len++] = g_enc_out[state][b0][1];
            state = g_enc_next[state][b0];
            uint8_t b1 = uncoded[i + 1];
            coded[c_len++] = g_enc_out[state][b1][0];
            state = g_enc_next[state][b1];
        }
    } else {
        /* R = 3/4: keep A0, B0, A1, B2 (drop B1, A2) */
        for (int i = 0; i < n_bits; i += 3) {
            uint8_t b0 = uncoded[i];
            coded[c_len++] = g_enc_out[state][b0][0];
            coded[c_len++] = g_enc_out[state][b0][1];
            state = g_enc_next[state][b0];
            uint8_t b1 = uncoded[i + 1];
            coded[c_len++] = g_enc_out[state][b1][0];
            state = g_enc_next[state][b1];
            uint8_t b2 = uncoded[i + 2];
            coded[c_len++] = g_enc_out[state][b2][1];
            state = g_enc_next[state][b2];
        }
    }

    /* Interleave + Gray QAM map per OFDM symbol */
    static const float qam16_tbl[4] = {-3.0f, -1.0f, 3.0f, 1.0f}; /* (00,01,10,11) */
    static const float qam64_tbl[8] = {-7.0f, -5.0f, -1.0f, -3.0f, 7.0f, 5.0f, 1.0f, 3.0f};
    static const float qam256_tbl[16] = {
        -15.0f, -13.0f, -9.0f, -11.0f, -1.0f, -3.0f, -7.0f, -5.0f,
         15.0f,  13.0f,  9.0f,  11.0f,  1.0f,  3.0f,  7.0f,  5.0f
    };
    const float inv_s2 = 0.7071067811865475f;
    const float inv_s10 = 0.31622776601683794f;
    const float inv_s42 = 0.1543033499620919f;
    const float inv_s170 = 0.07669649888473704f;

    uint8_t sym_bits[384];
    for (int s = 0; s < n_sym; ++s) {
        const uint8_t *src = coded + s * n_cbps;
        for (int k = 0; k < n_cbps; ++k) {
            sym_bits[g_int_map[mod_idx][k]] = src[k];
        }
        float *dst_re = out_re + s * 48;
        float *dst_im = out_im + s * 48;

        if (n_bpsc == 1) {
            for (int c = 0; c < 48; ++c) {
                dst_re[c] = sym_bits[c] ? 1.0f : -1.0f;
                dst_im[c] = 0.0f;
            }
        } else if (n_bpsc == 2) {
            for (int c = 0; c < 48; ++c) {
                dst_re[c] = sym_bits[2 * c] ? inv_s2 : -inv_s2;
                dst_im[c] = sym_bits[2 * c + 1] ? inv_s2 : -inv_s2;
            }
        } else if (n_bpsc == 4) {
            for (int c = 0; c < 48; ++c) {
                int idx_i = (sym_bits[4 * c] << 1) | sym_bits[4 * c + 1];
                int idx_q = (sym_bits[4 * c + 2] << 1) | sym_bits[4 * c + 3];
                dst_re[c] = qam16_tbl[idx_i] * inv_s10;
                dst_im[c] = qam16_tbl[idx_q] * inv_s10;
            }
        } else if (n_bpsc == 6) {
            for (int c = 0; c < 48; ++c) {
                int idx_i = (sym_bits[6 * c] << 2) | (sym_bits[6 * c + 1] << 1) | sym_bits[6 * c + 2];
                int idx_q = (sym_bits[6 * c + 3] << 2) | (sym_bits[6 * c + 4] << 1) | sym_bits[6 * c + 5];
                dst_re[c] = qam64_tbl[idx_i] * inv_s42;
                dst_im[c] = qam64_tbl[idx_q] * inv_s42;
            }
        } else {
            for (int c = 0; c < 48; ++c) {
                int idx_i = (sym_bits[8 * c] << 3) | (sym_bits[8 * c + 1] << 2) |
                            (sym_bits[8 * c + 2] << 1) | sym_bits[8 * c + 3];
                int idx_q = (sym_bits[8 * c + 4] << 3) | (sym_bits[8 * c + 5] << 2) |
                            (sym_bits[8 * c + 6] << 1) | sym_bits[8 * c + 7];
                dst_re[c] = qam256_tbl[idx_i] * inv_s170;
                dst_im[c] = qam256_tbl[idx_q] * inv_s170;
            }
        }
    }

    free(scratch);
    return n_sym;
}

static inline int8_t clamp_llr(float x) {
    int v = (int)lrintf(x);
    if (v > LLR_MAX) return LLR_MAX;
    if (v < -LLR_MAX) return -LLR_MAX;
    return (int8_t)v;
}

/*
 * Soft-decision 64-state Viterbi decoder (thread-safe, SIMD-friendly ACS).
 * llr_pairs has length 2 * n_steps (+ = bit 1, - = bit 0, 0 = erasure).
 * Writes n_steps decoded bits (0/1) to out_bits.
 */
static int viterbi_soft_impl(
    const int8_t *llr_pairs,
    int n_steps,
    int terminated,
    uint8_t *out_bits,
    uint8_t *tb_ext
) {
    init_tables();
    if (n_steps <= 0 || n_steps > MAX_TRELLIS_STEPS) {
        return -1;
    }

    uint8_t *tb_buf = tb_ext ? tb_ext : (uint8_t *)malloc((size_t)n_steps * 64u);
    if (!tb_buf) {
        return -1;
    }
    int16_t pm_a[64];
    int16_t pm_b[64];
    int16_t *cur_pm = pm_a;
    int16_t *nxt_pm = pm_b;

    cur_pm[0] = 0;
    for (int s = 1; s < 64; ++s) {
        cur_pm[s] = -16000;
    }

    for (int t = 0; t < n_steps; ++t) {
        int16_t l0 = (int16_t)llr_pairs[2 * t];
        int16_t l1 = (int16_t)llr_pairs[2 * t + 1];
        uint8_t *tb_row = tb_buf + (size_t)t * 64u;

#ifdef __AVX2__
        __m256i vl0 = _mm256_set1_epi16(l0);
        __m256i vl1 = _mm256_set1_epi16(l1);
        for (int chunk = 0; chunk < 2; ++chunk) {
            int h = chunk * 16;
            __m256i g0 = _mm256_loadu_si256((const __m256i *)(g_bf_g0 + h));
            __m256i g1 = _mm256_loadu_si256((const __m256i *)(g_bf_g1 + h));
            __m256i d = _mm256_add_epi16(_mm256_mullo_epi16(g0, vl0), _mm256_mullo_epi16(g1, vl1));
            __m256i p0 = _mm256_loadu_si256((const __m256i *)(cur_pm + h));
            __m256i p1 = _mm256_loadu_si256((const __m256i *)(cur_pm + h + 32));

            __m256i em0 = _mm256_add_epi16(p0, d);
            __m256i em1 = _mm256_sub_epi16(p1, d);
            __m256i es  = _mm256_cmpgt_epi16(em1, em0);
            __m256i ev  = _mm256_max_epi16(em0, em1);

            __m256i om0 = _mm256_sub_epi16(p0, d);
            __m256i om1 = _mm256_add_epi16(p1, d);
            __m256i os  = _mm256_cmpgt_epi16(om1, om0);
            __m256i ov  = _mm256_max_epi16(om0, om1);

            /* Interleave even/odd in-lane, then cross-lane permute 64-bit chunks */
            __m256i v_lo = _mm256_unpacklo_epi16(ev, ov);
            __m256i v_hi = _mm256_unpackhi_epi16(ev, ov);
            __m256i out0 = _mm256_permute2x128_si256(v_lo, v_hi, 0x20);
            __m256i out1 = _mm256_permute2x128_si256(v_lo, v_hi, 0x31);
            _mm256_storeu_si256((__m256i *)(nxt_pm + 2 * h), out0);
            _mm256_storeu_si256((__m256i *)(nxt_pm + 2 * h + 16), out1);

            __m256i s_lo = _mm256_unpacklo_epi16(es, os);
            __m256i s_hi = _mm256_unpackhi_epi16(es, os);
            __m256i s0   = _mm256_permute2x128_si256(s_lo, s_hi, 0x20);
            __m256i s1   = _mm256_permute2x128_si256(s_lo, s_hi, 0x31);
            __m256i packed = _mm256_packs_epi16(s0, s1);
            /* Fix packs_epi16 128-bit lane order + mask to 0/1 */
            packed = _mm256_permute4x64_epi64(packed, 0xD8);
            packed = _mm256_and_si256(packed, _mm256_set1_epi8(1));
            _mm256_storeu_si256((__m256i *)(tb_row + 2 * h), packed);
        }
        if ((t & 31) == 31) {
            __m256i vref = _mm256_set1_epi16(nxt_pm[0]);
            for (int i = 0; i < 64; i += 16) {
                __m256i v = _mm256_subs_epi16(_mm256_loadu_si256((const __m256i *)(nxt_pm + i)), vref);
                _mm256_storeu_si256((__m256i *)(nxt_pm + i), v);
            }
        }
#else
        int16_t e_val[32], o_val[32];
        uint8_t e_sel[32], o_sel[32];

        for (int h = 0; h < 32; ++h) {
            int16_t d = (int16_t)(g_bf_g0[h] * l0 + g_bf_g1[h] * l1);
            int16_t p0 = cur_pm[h];
            int16_t p1 = cur_pm[h + 32];

            int16_t em0 = (int16_t)(p0 + d);
            int16_t em1 = (int16_t)(p1 - d);
            uint8_t es = (em1 > em0) ? 1u : 0u;
            e_val[h] = es ? em1 : em0;
            e_sel[h] = es;

            int16_t om0 = (int16_t)(p0 - d);
            int16_t om1 = (int16_t)(p1 + d);
            uint8_t os = (om1 > om0) ? 1u : 0u;
            o_val[h] = os ? om1 : om0;
            o_sel[h] = os;
        }

        if ((t & 31) == 31) {
            int16_t ref = e_val[0];
            for (int h = 0; h < 32; ++h) {
                int32_t de = (int32_t)e_val[h] - (int32_t)ref;
                int32_t d_o = (int32_t)o_val[h] - (int32_t)ref;
                if (de < -16000) de = -16000; else if (de > 16000) de = 16000;
                if (d_o < -16000) d_o = -16000; else if (d_o > 16000) d_o = 16000;
                nxt_pm[2 * h] = (int16_t)de;
                nxt_pm[2 * h + 1] = (int16_t)d_o;
                tb_row[2 * h] = e_sel[h];
                tb_row[2 * h + 1] = o_sel[h];
            }
        } else {
            for (int h = 0; h < 32; ++h) {
                nxt_pm[2 * h] = e_val[h];
                nxt_pm[2 * h + 1] = o_val[h];
                tb_row[2 * h] = e_sel[h];
                tb_row[2 * h + 1] = o_sel[h];
            }
        }
#endif
        int16_t *tmp = cur_pm;
        cur_pm = nxt_pm;
        nxt_pm = tmp;
    }

    int st = 0;
    if (!terminated) {
        int16_t best = cur_pm[0];
        for (int s = 1; s < 64; ++s) {
            if (cur_pm[s] > best) {
                best = cur_pm[s];
                st = s;
            }
        }
    }

    for (int t = n_steps - 1; t >= 0; --t) {
        out_bits[t] = (uint8_t)(st & 1);
        int msb = (int)tb_buf[(size_t)t * 64u + (size_t)st];
        st = (st >> 1) | (msb << 5);
    }
    if (!tb_ext) {
        free(tb_buf);
    }
    return 0;
}

void ofdm_viterbi_soft(const int8_t *llr_pairs, int n_steps, int terminated, uint8_t *out_bits) {
    (void)viterbi_soft_impl(llr_pairs, n_steps, terminated, out_bits, NULL);
}

/*
 * Soft-demap one OFDM symbol (48 equalized subcarriers + 48 CSI weights)
 * directly into deinterleaved LLR buffer (n_cbps int8 entries).
 */
static void demap_deint_symbol(
    const float *eq_re,
    const float *eq_im,
    const float *csi_w,
    int mod_idx,
    int8_t *out_deint_llr
) {
    int8_t tmp[384];
    const uint16_t *map = g_deint_map[mod_idx];

    if (mod_idx == 0) {
        /* BPSK: scale 20 */
        for (int c = 0; c < 48; ++c) {
            float w = csi_w ? (20.0f * csi_w[c]) : 20.0f;
            tmp[c] = clamp_llr(eq_re[c] * w);
        }
        for (int j = 0; j < 48; ++j) {
            out_deint_llr[map[j]] = tmp[j];
        }
    } else if (mod_idx == 1) {
        /* QPSK: sqrt(2) * 20 = 28.284 */
        const float k = 28.2842712f;
        for (int c = 0; c < 48; ++c) {
            float w = csi_w ? (k * csi_w[c]) : k;
            tmp[2 * c]     = clamp_llr(eq_re[c] * w);
            tmp[2 * c + 1] = clamp_llr(eq_im[c] * w);
        }
        for (int j = 0; j < 96; ++j) {
            out_deint_llr[map[j]] = tmp[j];
        }
    } else if (mod_idx == 2) {
        /* 16-QAM: u = val * sqrt(10) */
        const float s10 = 3.16227766f;
        const float scale = 12.0f;
        for (int c = 0; c < 48; ++c) {
            float w = csi_w ? (scale * csi_w[c]) : scale;
            float ur = eq_re[c] * s10;
            float ui = eq_im[c] * s10;
            float aur = fabsf(ur);
            float aui = fabsf(ui);
            float l0r = (aur <= 2.0f) ? ur : (ur > 0.0f ? (2.0f * ur - 2.0f) : (2.0f * ur + 2.0f));
            float l1r = 2.0f - aur;
            float l0i = (aui <= 2.0f) ? ui : (ui > 0.0f ? (2.0f * ui - 2.0f) : (2.0f * ui + 2.0f));
            float l1i = 2.0f - aui;
            tmp[4 * c]     = clamp_llr(l0r * w);
            tmp[4 * c + 1] = clamp_llr(l1r * w);
            tmp[4 * c + 2] = clamp_llr(l0i * w);
            tmp[4 * c + 3] = clamp_llr(l1i * w);
        }
        for (int j = 0; j < 192; ++j) {
            out_deint_llr[map[j]] = tmp[j];
        }
    } else if (mod_idx == 3) {
        /* 64-QAM: u = val * sqrt(42) */
        const float s42 = 6.4807407f;
        const float scale = 8.0f;
        for (int c = 0; c < 48; ++c) {
            float w = csi_w ? (scale * csi_w[c]) : scale;
            float axes[2] = { eq_re[c] * s42, eq_im[c] * s42 };
            for (int a = 0; a < 2; ++a) {
                float u = axes[a];
                float au = fabsf(u);
                float sg = (u >= 0.0f) ? 1.0f : -1.0f;
                float l0;
                if (au <= 2.0f) l0 = u;
                else if (au <= 4.0f) l0 = 2.0f * (u - sg);
                else if (au <= 6.0f) l0 = 3.0f * (u - 2.0f * sg);
                else l0 = 4.0f * (u - 3.0f * sg);

                float l1;
                if (au <= 2.0f) l1 = 2.0f * (3.0f - au);
                else if (au <= 6.0f) l1 = 4.0f - au;
                else l1 = 2.0f * (5.0f - au);

                float l2 = (au <= 4.0f) ? (au - 2.0f) : (6.0f - au);

                int base = 6 * c + 3 * a;
                tmp[base]     = clamp_llr(l0 * w);
                tmp[base + 1] = clamp_llr(l1 * w);
                tmp[base + 2] = clamp_llr(l2 * w);
            }
        }
        for (int j = 0; j < 288; ++j) {
            out_deint_llr[map[j]] = tmp[j];
        }
    } else {
        /* 256-QAM: u = val * sqrt(170), exact max-log 16-PAM LLRs */
        const float s170 = 13.038404810405298f;
        const float scale = 8.0f;
        for (int c = 0; c < 48; ++c) {
            float w = csi_w ? (scale * csi_w[c]) : scale;
            float axes[2] = { eq_re[c] * s170, eq_im[c] * s170 };
            for (int a = 0; a < 2; ++a) {
                float u = axes[a];
                float au = fabsf(u);
                float sg = (u >= 0.0f) ? 1.0f : -1.0f;

                int k0 = (int)(au * 0.5f);
                if (k0 > 7) k0 = 7;
                float l0 = (float)(k0 + 1) * (u - (float)k0 * sg);

                float l1;
                if (au <= 2.0f)       l1 = 4.0f * (5.0f - au);
                else if (au <= 4.0f)  l1 = 3.0f * (6.0f - au);
                else if (au <= 6.0f)  l1 = 2.0f * (7.0f - au);
                else if (au <= 10.0f) l1 = 8.0f - au;
                else if (au <= 12.0f) l1 = 2.0f * (9.0f - au);
                else if (au <= 14.0f) l1 = 3.0f * (10.0f - au);
                else                  l1 = 4.0f * (11.0f - au);

                float l2;
                if (au <= 2.0f)       l2 = 2.0f * (au - 3.0f);
                else if (au <= 6.0f)  l2 = au - 4.0f;
                else if (au <= 8.0f)  l2 = 2.0f * (au - 5.0f);
                else if (au <= 10.0f) l2 = 2.0f * (11.0f - au);
                else if (au <= 14.0f) l2 = 12.0f - au;
                else                  l2 = 2.0f * (13.0f - au);

                float l3;
                if (au <= 4.0f)       l3 = au - 2.0f;
                else if (au <= 8.0f)  l3 = 6.0f - au;
                else if (au <= 12.0f) l3 = au - 10.0f;
                else                  l3 = 14.0f - au;

                int base = 8 * c + 4 * a;
                tmp[base]     = clamp_llr(l0 * w);
                tmp[base + 1] = clamp_llr(l1 * w);
                tmp[base + 2] = clamp_llr(l2 * w);
                tmp[base + 3] = clamp_llr(l3 * w);
            }
        }
        for (int j = 0; j < 384; ++j) {
            out_deint_llr[map[j]] = tmp[j];
        }
    }
}

/*
 * Decode L-SIG from 48 equalized BPSK subcarriers.
 * Returns 0 on success, writing rate_mbps, psdu_len, parity_ok, tail_ok.
 */
int ofdm_decode_lsig(
    const float *eq_re,
    const float *csi_w,
    int *out_rate_mbps,
    int *out_psdu_len,
    int *out_parity_ok,
    int *out_tail_ok
) {
    init_tables();
    static const int rate_lut[16] = {
        0, 48, 0, 54, 0, 12, 0, 18,
        0, 24, 72, 36, 0,  6, 0,  9
    };

    int8_t llr[48];
    demap_deint_symbol(eq_re, NULL, csi_w, 0, llr);

    uint8_t bits[24];
    ofdm_viterbi_soft(llr, 24, 1, bits);

    int r4 = (bits[0] << 3) | (bits[1] << 2) | (bits[2] << 1) | bits[3];
    int rate = rate_lut[r4];
    int len = 0;
    for (int b = 0; b < 12; ++b) {
        len |= ((int)bits[5 + b]) << b;
    }
    int parity = 0;
    for (int i = 0; i < 18; ++i) {
        parity ^= bits[i];
    }
    int tail_sum = 0;
    for (int i = 18; i < 24; ++i) {
        tail_sum += bits[i];
    }

    *out_rate_mbps = rate;
    *out_psdu_len = len;
    *out_parity_ok = (parity == 0) ? 1 : 0;
    *out_tail_ok = (tail_sum == 0) ? 1 : 0;
    return (rate > 0 && parity == 0 && tail_sum == 0 && len >= 4 && len <= 4095) ? 0 : -1;
}

/*
 * Decode DATA symbols (eq_re/eq_im: n_sym * 48 floats) for a validated L-SIG.
 * Performs soft-LLR demapping -> deinterleaving -> depuncturing -> 64-state
 * soft Viterbi -> self-sync descrambling -> byte packing -> IEEE CRC-32 check.
 *
 * Returns 0 if CRC-32 matches, -1 on parameter error, 1 if CRC mismatch.
 * out_psdu receives psdu_len bytes (including the 4-byte FCS).
 */
int ofdm_decode_psdu(
    const float *eq_re,
    const float *eq_im,
    const float *csi_w,
    int rate_mbps,
    int psdu_len,
    int n_sym,
    uint8_t *out_psdu,
    int *out_service_ok,
    int *out_fcs_ok
) {
    init_tables();
    int n_bpsc, n_cbps, n_dbps, code_rate, mod_idx;
    if (rate_to_params(rate_mbps, &n_bpsc, &n_cbps, &n_dbps, &code_rate, &mod_idx) != 0) {
        return -1;
    }
    if (psdu_len < 4 || psdu_len > 4095) {
        return -1;
    }
    int req_syms = (16 + psdu_len * 8 + 6 + n_dbps - 1) / n_dbps;
    if (n_sym < req_syms || req_syms * n_dbps > MAX_TRELLIS_STEPS) {
        return -1;
    }

    int n_coded = req_syms * n_cbps;
    int max_dep = (code_rate == 0) ? n_coded : (code_rate == 1 ? (n_coded / 3) * 4 : (n_coded / 4) * 6);
    int n_steps = max_dep / 2;
    if (n_steps <= 0 || n_steps > MAX_TRELLIS_STEPS) {
        return -1;
    }

    size_t sz_deint = (size_t)n_coded;
    size_t sz_depunc = (size_t)max_dep;
    size_t sz_vit = (size_t)n_steps;
    size_t sz_tb = (size_t)n_steps * 64u;
    uint8_t *scratch = (uint8_t *)malloc(sz_deint + sz_depunc + sz_vit + sz_tb);
    if (!scratch) {
        return -1;
    }
    int8_t *deint_llr = (int8_t *)scratch;
    int8_t *depunc_llr = (int8_t *)(scratch + sz_deint);
    uint8_t *vit_bits = scratch + sz_deint + sz_depunc;
    uint8_t *tb_buf = vit_bits + sz_vit;

    for (int s = 0; s < req_syms; ++s) {
        demap_deint_symbol(
            eq_re + s * 48,
            eq_im + s * 48,
            csi_w,
            mod_idx,
            deint_llr + s * n_cbps
        );
    }

    int dep_len = 0;
    if (code_rate == 0) {
        memcpy(depunc_llr, deint_llr, (size_t)n_coded);
        dep_len = n_coded;
    } else if (code_rate == 1) {
        /* R = 2/3: 3 coded bits -> 4 depunctured bits */
        for (int i = 0; i < n_coded; i += 3) {
            depunc_llr[dep_len++] = deint_llr[i];
            depunc_llr[dep_len++] = deint_llr[i + 1];
            depunc_llr[dep_len++] = deint_llr[i + 2];
            depunc_llr[dep_len++] = 0;
        }
    } else {
        /* R = 3/4: 4 coded bits -> 6 depunctured bits */
        for (int i = 0; i < n_coded; i += 4) {
            depunc_llr[dep_len++] = deint_llr[i];
            depunc_llr[dep_len++] = deint_llr[i + 1];
            depunc_llr[dep_len++] = deint_llr[i + 2];
            depunc_llr[dep_len++] = 0;
            depunc_llr[dep_len++] = 0;
            depunc_llr[dep_len++] = deint_llr[i + 3];
        }
    }

    n_steps = dep_len / 2;
    if (viterbi_soft_impl(depunc_llr, n_steps, 0, vit_bits, tb_buf) != 0) {
        free(scratch);
        return -1;
    }

    /* Self-synchronizing descrambler recovery from first 7 SERVICE bits */
    uint8_t x0 = vit_bits[2] ^ vit_bits[6];
    uint8_t x1 = vit_bits[1] ^ vit_bits[5];
    uint8_t x2 = vit_bits[0] ^ vit_bits[4];
    uint8_t x3 = x0 ^ vit_bits[3];
    uint8_t x4 = x1 ^ vit_bits[2];
    uint8_t x5 = x2 ^ vit_bits[1];
    uint8_t x6 = x3 ^ vit_bits[0];
    uint8_t sr = (uint8_t)(x0 | (x1 << 1) | (x2 << 2) | (x3 << 3) | (x4 << 4) | (x5 << 5) | (x6 << 6));

    int svc_err = 0;
    for (int i = 0; i < 16; ++i) {
        uint8_t fb = ((sr >> 6) ^ (sr >> 3)) & 1u;
        uint8_t db = fb ^ vit_bits[i];
        if (i >= 7 && db != 0) {
            svc_err = 1;
        }
        sr = (uint8_t)(((sr << 1) | fb) & 0x7Fu);
    }

    for (int k = 0; k < psdu_len; ++k) {
        uint8_t byte_val = 0;
        const uint8_t *vb = vit_bits + 16 + k * 8;
        for (int b = 0; b < 8; ++b) {
            uint8_t fb = ((sr >> 6) ^ (sr >> 3)) & 1u;
            uint8_t db = fb ^ vb[b];
            byte_val |= (uint8_t)(db << b);
            sr = (uint8_t)(((sr << 1) | fb) & 0x7Fu);
        }
        out_psdu[k] = byte_val;
    }

    free(scratch);

    uint32_t calc_crc = ofdm_crc32(out_psdu, psdu_len - 4);
    uint32_t rx_crc = (uint32_t)out_psdu[psdu_len - 4]
                    | ((uint32_t)out_psdu[psdu_len - 3] << 8)
                    | ((uint32_t)out_psdu[psdu_len - 2] << 16)
                    | ((uint32_t)out_psdu[psdu_len - 1] << 24);

    int fcs_ok = (calc_crc == rx_crc) ? 1 : 0;
    *out_service_ok = (svc_err == 0) ? 1 : 0;
    *out_fcs_ok = fcs_ok;
    return fcs_ok ? 0 : 1;
}

/*
 * Compute RMS EVM (linear ratio, e.g. 0.05 = 5%, and dB) over n_sym * 48 equalized subcarriers.
 */
float ofdm_compute_evm(const float *eq_re, const float *eq_im, int n_sym, int rate_mbps) {
    int n_bpsc, n_cbps, n_dbps, code_rate, mod_idx;
    if (rate_to_params(rate_mbps, &n_bpsc, &n_cbps, &n_dbps, &code_rate, &mod_idx) != 0 || n_sym <= 0) {
        return 1.0f;
    }
    int n = n_sym * 48;
    double err_sum = 0.0;
    double ref_sum = 0.0;

    if (mod_idx == 0) {
        for (int i = 0; i < n; ++i) {
            float xr = (eq_re[i] >= 0.0f) ? 1.0f : -1.0f;
            float dr = eq_re[i] - xr;
            float di = eq_im[i];
            err_sum += (double)(dr * dr + di * di);
            ref_sum += 1.0;
        }
    } else if (mod_idx == 1) {
        const float k = 0.7071067811865475f;
        for (int i = 0; i < n; ++i) {
            float xr = (eq_re[i] >= 0.0f) ? k : -k;
            float xi = (eq_im[i] >= 0.0f) ? k : -k;
            float dr = eq_re[i] - xr;
            float di = eq_im[i] - xi;
            err_sum += (double)(dr * dr + di * di);
            ref_sum += 1.0;
        }
    } else if (mod_idx == 2) {
        const float s10 = 3.16227766f;
        const float inv_s10 = 0.316227766f;
        for (int i = 0; i < n; ++i) {
            float ur = eq_re[i] * s10;
            float ui = eq_im[i] * s10;
            float xr = ((ur >= 0.0f) ? ((fabsf(ur) < 2.0f) ? 1.0f : 3.0f) : ((fabsf(ur) < 2.0f) ? -1.0f : -3.0f)) * inv_s10;
            float xi = ((ui >= 0.0f) ? ((fabsf(ui) < 2.0f) ? 1.0f : 3.0f) : ((fabsf(ui) < 2.0f) ? -1.0f : -3.0f)) * inv_s10;
            float dr = eq_re[i] - xr;
            float di = eq_im[i] - xi;
            err_sum += (double)(dr * dr + di * di);
            ref_sum += (double)(xr * xr + xi * xi);
        }
    } else if (mod_idx == 3) {
        const float s42 = 6.4807407f;
        const float inv_s42 = 0.15430335f;
        for (int i = 0; i < n; ++i) {
            float ur = eq_re[i] * s42;
            float ui = eq_im[i] * s42;
            float aur = fabsf(ur);
            float aui = fabsf(ui);
            float lr = (aur < 2.0f) ? 1.0f : ((aur < 4.0f) ? 3.0f : ((aur < 6.0f) ? 5.0f : 7.0f));
            float li = (aui < 2.0f) ? 1.0f : ((aui < 4.0f) ? 3.0f : ((aui < 6.0f) ? 5.0f : 7.0f));
            float xr = ((ur >= 0.0f) ? lr : -lr) * inv_s42;
            float xi = ((ui >= 0.0f) ? li : -li) * inv_s42;
            float dr = eq_re[i] - xr;
            float di = eq_im[i] - xi;
            err_sum += (double)(dr * dr + di * di);
            ref_sum += (double)(xr * xr + xi * xi);
        }
    } else {
        const float s170 = 13.038404810405298f;
        const float inv_s170 = 0.07669649888473704f;
        for (int i = 0; i < n; ++i) {
            float ur = eq_re[i] * s170;
            float ui = eq_im[i] * s170;
            float aur = fabsf(ur);
            float aui = fabsf(ui);
            int kr = (int)(aur * 0.5f);
            if (kr > 7) kr = 7;
            int ki = (int)(aui * 0.5f);
            if (ki > 7) ki = 7;
            float lr = (float)(2 * kr + 1);
            float li = (float)(2 * ki + 1);
            float xr = ((ur >= 0.0f) ? lr : -lr) * inv_s170;
            float xi = ((ui >= 0.0f) ? li : -li) * inv_s170;
            float dr = eq_re[i] - xr;
            float di = eq_im[i] - xi;
            err_sum += (double)(dr * dr + di * di);
            ref_sum += (double)(xr * xr + xi * xi);
        }
    }
    return (float)sqrt(err_sum / (ref_sum + 1e-18));
}

static void fft64(const float *in_re, const float *in_im, float *out_re, float *out_im) {
    for (int i = 0; i < 64; ++i) {
        int r = g_bitrev64[i];
        out_re[i] = in_re[r];
        out_im[i] = in_im[r];
    }
    for (int stage = 0; stage < 6; ++stage) {
        int half = 1 << stage;
        int step = half << 1;
        int tw_stride = 32 >> stage;
        for (int base = 0; base < 64; base += step) {
            for (int k = 0; k < half; ++k) {
                int i0 = base + k;
                int i1 = i0 + half;
                int tw_idx = k * tw_stride;
                float wr = g_tw64_re[tw_idx];
                float wi = g_tw64_im[tw_idx];
                float xr = out_re[i1];
                float xi = out_im[i1];
                float tr = wr * xr - wi * xi;
                float ti = wr * xi + wi * xr;
                out_re[i1] = out_re[i0] - tr;
                out_im[i1] = out_im[i0] - ti;
                out_re[i0] += tr;
                out_im[i0] += ti;
            }
        }
    }
}

/*
 * End-to-end gated IQ frame decoder in C99 (from int16 interleaved IQ or float32 IQ).
 * iq_i16 is interleaved [I0, Q0, I1, Q1, ...] of length 2 * n_samples (starting at T1[0] - pre_ltf).
 * If iq_i16 != NULL, reads int16; otherwise reads iq_f32_re, iq_f32_im.
 * Returns 0 on valid FCS, 1 on decode/FCS fail, -1 on truncated/invalid L-SIG.
 */
int ofdm_decode_frame_iq(
    const int16_t *iq_i16,
    const float *iq_f32_re,
    const float *iq_f32_im,
    int n_samples,
    int pre_ltf_samples,
    int cfo_comp_done,
    int *out_rate_mbps,
    int *out_psdu_len,
    int *out_n_syms,
    int *out_parity_ok,
    int *out_tail_ok,
    int *out_service_ok,
    int *out_fcs_ok,
    float *out_evm_ratio,
    float *out_cpe_rad,
    float *out_slope_rad,
    uint8_t *out_psdu,
    float *out_eq_re,
    float *out_eq_im,
    int max_eq_syms
) {
    init_tables();
    *out_rate_mbps = 0;
    *out_psdu_len = 0;
    *out_n_syms = 0;
    *out_parity_ok = 0;
    *out_tail_ok = 0;
    *out_service_ok = 0;
    *out_fcs_ok = 0;
    *out_evm_ratio = 1.0f;
    *out_cpe_rad = 0.0f;
    *out_slope_rad = 0.0f;

    if (n_samples < pre_ltf_samples + 208) {
        return -1;
    }

    int rc = -1;
    int work_n = n_samples - pre_ltf_samples;
    float *w_re = (float *)malloc((size_t)work_n * sizeof(float));
    float *w_im = (float *)malloc((size_t)work_n * sizeof(float));
    float *eq_re = NULL;
    float *eq_im = NULL;
    if (!w_re || !w_im) {
        goto cleanup;
    }

    if (iq_i16) {
        const int16_t *p = iq_i16 + (size_t)pre_ltf_samples * 2u;
        for (int i = 0; i < work_n; ++i) {
            w_re[i] = (float)p[2 * i];
            w_im[i] = (float)p[2 * i + 1];
        }
    } else {
        memcpy(w_re, iq_f32_re + pre_ltf_samples, (size_t)work_n * sizeof(float));
        memcpy(w_im, iq_f32_im + pre_ltf_samples, (size_t)work_n * sizeof(float));
    }

    if (!cfo_comp_done) {
        double c_re = 0.0, c_im = 0.0;
        for (int i = 0; i < 64; ++i) {
            float a_r = w_re[i], a_i = w_im[i];
            float b_r = w_re[i + 64], b_i = w_im[i + 64];
            c_re += (double)(a_r * b_r + a_i * b_i);
            c_im += (double)(a_i * b_r - a_r * b_i);
        }
        float fine = (float)(atan2(c_im, c_re) / 64.0);
        if (fabsf(fine) > 1e-6f) {
            float cr = cosf(fine), ci = sinf(fine);
            float pr = 1.0f, pi = 0.0f;
            for (int i = 0; i < work_n; ++i) {
                float xr = w_re[i], xi = w_im[i];
                w_re[i] = xr * pr - xi * pi;
                w_im[i] = xr * pi + xi * pr;
                float npr = pr * cr - pi * ci;
                float npi = pr * ci + pi * cr;
                pr = npr;
                pi = npi;
            }
        }
    }

    /* LTF channel estimation: average T1 and T2 */
    float ltf_re[64], ltf_im[64], h_fft_re[64], h_fft_im[64];
    for (int i = 0; i < 64; ++i) {
        ltf_re[i] = 0.5f * (w_re[i] + w_re[i + 64]);
        ltf_im[i] = 0.5f * (w_im[i] + w_im[i + 64]);
    }
    fft64(ltf_re, ltf_im, h_fft_re, h_fft_im);

    float h_sub_re[52], h_sub_im[52];
    for (int i = 0; i < 52; ++i) {
        int bin = g_sub_bins[i];
        float ref = (float)g_lts_ref[i];
        h_sub_re[i] = h_fft_re[bin] * ref;
        h_sub_im[i] = h_fft_im[bin] * ref;
    }

    float inv_h_re[48], inv_h_im[48], csi_w[48];
    float sum_mag2 = 0.0f;
    for (int i = 0; i < 48; ++i) {
        int si = g_data_in_sub[i];
        float hr = h_sub_re[si], hi = h_sub_im[si];
        float m2 = hr * hr + hi * hi;
        float denom = (m2 > 1e-12f) ? m2 : 1e-12f;
        inv_h_re[i] = hr / denom;
        inv_h_im[i] = -hi / denom;
        csi_w[i] = m2;
        sum_mag2 += m2;
    }
    float inv_mean = 48.0f / ((sum_mag2 > 1e-12f) ? sum_mag2 : 1e-12f);
    for (int i = 0; i < 48; ++i) {
        csi_w[i] *= inv_mean;
    }

    float hp_conj_re[4], hp_conj_im[4];
    for (int m = 0; m < 4; ++m) {
        int si = g_pilot_in_sub[m];
        hp_conj_re[m] = h_sub_re[si];
        hp_conj_im[m] = -h_sub_im[si];
    }

    /* Decode L-SIG (symbol 0 at offset 128 + 16 = 144) */
    float y_re[64], y_im[64];
    fft64(w_re + 144, w_im + 144, y_re, y_im);

    float zp_re[4], zp_im[4];
    float sum_zp_re = 0.0f, sum_zp_im = 0.0f;
    for (int m = 0; m < 4; ++m) {
        int bin = g_pilot_bins[m];
        float yr = y_re[bin], yi = y_im[bin];
        float p = g_pilot_base[m];
        float zr = (yr * hp_conj_re[m] - yi * hp_conj_im[m]) * p;
        float zi = (yr * hp_conj_im[m] + yi * hp_conj_re[m]) * p;
        zp_re[m] = zr;
        zp_im[m] = zi;
        sum_zp_re += zr;
        sum_zp_im += zi;
    }
    float cpe0 = atan2f(sum_zp_im, sum_zp_re);
    /* L-SIG is always 1 symbol; keep CPE-only (|tau_0| < 0.003 smp) to avoid 4-pilot noise */
    float slope0 = 0.0f;

    float eq_lsig_re[48];
    for (int c = 0; c < 48; ++c) {
        int bin = g_data_bins[c];
        float yr = y_re[bin], yi = y_im[bin];
        float er = yr * inv_h_re[c] - yi * inv_h_im[c];
        float ei = yr * inv_h_im[c] + yi * inv_h_re[c];
        float ang = -(cpe0 + slope0 * (float)g_data_sc[c]);
        eq_lsig_re[c] = er * cosf(ang) - ei * sinf(ang);
    }

    int rate = 0, psdu_len = 0, par_ok = 0, tail_ok = 0;
    int lsig_rc = ofdm_decode_lsig(eq_lsig_re, csi_w, &rate, &psdu_len, &par_ok, &tail_ok);
    *out_rate_mbps = rate;
    *out_psdu_len = psdu_len;
    *out_parity_ok = par_ok;
    *out_tail_ok = tail_ok;

    if (lsig_rc != 0) {
        goto cleanup;
    }

    int n_bpsc, n_cbps, n_dbps, code_rate, mod_idx;
    if (rate_to_params(rate, &n_bpsc, &n_cbps, &n_dbps, &code_rate, &mod_idx) != 0) {
        goto cleanup;
    }

    int req_syms = (16 + psdu_len * 8 + 6 + n_dbps - 1) / n_dbps;
    *out_n_syms = req_syms;
    if (work_n < 208 + req_syms * 79 || req_syms * n_dbps > MAX_TRELLIS_STEPS) {
        goto cleanup;
    }

    eq_re = (float *)malloc((size_t)req_syms * 48u * sizeof(float));
    eq_im = (float *)malloc((size_t)req_syms * 48u * sizeof(float));
    if (!eq_re || !eq_im) {
        goto cleanup;
    }

    const float two_pi = 6.28318530717958647692f;
    const float two_pi_64 = two_pi / 64.0f;
    const float pi_64 = 0.5f * two_pi_64;
    const float alpha_sfo = 0.25f;
    const float beta_sfo = 0.03125f;
    float theta_state = 0.0f;
    float omega_state = 0.0f;
    int pending_slip = 0;
    int cur_off = 208;

    double sum_cpe = 0.0, sum_slope = 0.0;
    for (int s = 0; s < req_syms; ++s) {
        int cp_len = 16 + pending_slip;
        if (cur_off + cp_len + 64 > work_n) {
            goto cleanup;
        }
        fft64(w_re + cur_off + cp_len, w_im + cur_off + cp_len, y_re, y_im);

        float pol = (float)g_polarity[(1 + s) % 127];
        sum_zp_re = 0.0f;
        sum_zp_im = 0.0f;
        for (int m = 0; m < 4; ++m) {
            int bin = g_pilot_bins[m];
            float yr = y_re[bin], yi = y_im[bin];
            float p = g_pilot_base[m] * pol;
            float zr = (yr * hp_conj_re[m] - yi * hp_conj_im[m]) * p;
            float zi = (yr * hp_conj_im[m] + yi * hp_conj_re[m]) * p;
            zp_re[m] = zr;
            zp_im[m] = zi;
            sum_zp_re += zr;
            sum_zp_im += zi;
        }
        float cpe = atan2f(sum_zp_im, sum_zp_re);
        float sd_re = 0.0f, sd_im = 0.0f;
        for (int m = 0; m < 3; ++m) {
            sd_re += zp_re[m + 1] * zp_re[m] + zp_im[m + 1] * zp_im[m];
            sd_im += zp_im[m + 1] * zp_re[m] - zp_re[m + 1] * zp_im[m];
        }
        float slope_meas = atan2f(sd_im, sd_re) / 14.0f;
        float theta_pred = theta_state + omega_state + (float)pending_slip * two_pi_64;
        float err_th = atan2f(sinf(slope_meas - theta_pred), cosf(slope_meas - theta_pred));
        theta_state = atan2f(sinf(theta_pred + alpha_sfo * err_th), cosf(theta_pred + alpha_sfo * err_th));
        omega_state += beta_sfo * err_th;
        if (omega_state > 0.002f) omega_state = 0.002f;
        if (omega_state < -0.002f) omega_state = -0.002f;
        float slope = theta_state;

        sum_cpe += (double)cpe;
        sum_slope += (double)slope;

        /* Linear phase across subcarriers via precomputed subcarrier rotation phasors */
        float c_step = cosf(-slope), s_step = sinf(-slope);
        float c_neg26 = cosf(-(cpe + slope * -26.0f));
        float s_neg26 = sinf(-(cpe + slope * -26.0f));
        float c_pos1  = cosf(-(cpe + slope * 1.0f));
        float s_pos1  = sinf(-(cpe + slope * 1.0f));

        /* Compute rotation phasor for each of the 48 data subcarriers without per-SC trig */
        float rot_r[48], rot_i[48];
        float pr = c_neg26, pi = s_neg26;
        /* Subcarriers -26..-1 occupy indices 0..23 with gaps at -21 (idx 5) and -7 (idx 19) */
        for (int sc = -26, c = 0; sc <= -1; ++sc) {
            if (sc != -21 && sc != -7) {
                rot_r[c] = pr;
                rot_i[c] = pi;
                ++c;
            }
            float npr = pr * c_step - pi * s_step;
            float npi = pr * s_step + pi * c_step;
            pr = npr;
            pi = npi;
        }
        pr = c_pos1;
        pi = s_pos1;
        for (int sc = 1, c = 24; sc <= 26; ++sc) {
            if (sc != 7 && sc != 21) {
                rot_r[c] = pr;
                rot_i[c] = pi;
                ++c;
            }
            float npr = pr * c_step - pi * s_step;
            float npi = pr * s_step + pi * c_step;
            pr = npr;
            pi = npi;
        }

        float *dst_r = eq_re + s * 48;
        float *dst_i = eq_im + s * 48;
        for (int c = 0; c < 48; ++c) {
            int bin = g_data_bins[c];
            float yr = y_re[bin], yi = y_im[bin];
            float er = yr * inv_h_re[c] - yi * inv_h_im[c];
            float ei = yr * inv_h_im[c] + yi * inv_h_re[c];
            float ca = rot_r[c], sa = rot_i[c];
            dst_r[c] = er * ca - ei * sa;
            dst_i[c] = er * sa + ei * ca;
        }

        cur_off += cp_len + 64;
        float theta_next = theta_state + omega_state;
        if (theta_next > pi_64) {
            pending_slip = -1;
        } else if (theta_next < -pi_64) {
            pending_slip = 1;
        } else {
            pending_slip = 0;
        }
    }

    *out_cpe_rad = (float)(sum_cpe / (double)req_syms);
    *out_slope_rad = (float)(sum_slope / (double)req_syms);

    int svc_ok = 0, fcs_ok = 0;
    int dec_rc = ofdm_decode_psdu(
        eq_re, eq_im, csi_w, rate, psdu_len, req_syms,
        out_psdu, &svc_ok, &fcs_ok
    );
    *out_service_ok = svc_ok;
    *out_fcs_ok = fcs_ok;
    *out_evm_ratio = ofdm_compute_evm(eq_re, eq_im, req_syms, rate);

    if (out_eq_re && out_eq_im && max_eq_syms > 0) {
        int copy_syms = (req_syms < max_eq_syms) ? req_syms : max_eq_syms;
        memcpy(out_eq_re, eq_re, (size_t)copy_syms * 48u * sizeof(float));
        memcpy(out_eq_im, eq_im, (size_t)copy_syms * 48u * sizeof(float));
    }

    rc = dec_rc;

cleanup:
    free(eq_re);
    free(eq_im);
    free(w_re);
    free(w_im);
    return rc;
}

static inline uint8_t gf_mul(uint8_t a, uint8_t b) {
    if (a == 0 || b == 0) return 0;
    return g_gf_exp[(int)g_gf_log[a] + (int)g_gf_log[b]];
}

/*
 * Generate m GF(256) Cauchy parity chunks from k data chunks of chunk_bytes each.
 * data_flat: k * chunk_bytes bytes; parity_flat: m * chunk_bytes bytes.
 * Requires k + m <= 255. Returns 0 on success, -1 on invalid args.
 */
int ofdm_gf256_encode(const uint8_t *data_flat, int k, int m, int chunk_bytes, uint8_t *parity_flat) {
    init_tables();
    if (k < 1 || m < 1 || k + m > 255 || chunk_bytes < 1) {
        return -1;
    }
    memset(parity_flat, 0, (size_t)m * (size_t)chunk_bytes);
    for (int r = 0; r < m; ++r) {
        uint8_t *dst = parity_flat + (size_t)r * (size_t)chunk_bytes;
        for (int c = 0; c < k; ++c) {
            uint8_t coef = g_gf_inv[(uint8_t)(r ^ (m + c))];
            const uint8_t *src = data_flat + (size_t)c * (size_t)chunk_bytes;
            int lcoef = (int)g_gf_log[coef];
            for (int b = 0; b < chunk_bytes; ++b) {
                uint8_t v = src[b];
                if (v) {
                    dst[b] ^= g_gf_exp[lcoef + (int)g_gf_log[v]];
                }
            }
        }
    }
    return 0;
}

/*
 * Reconstruct all k data chunks from ANY k received chunks (data or parity).
 * pkt_ids[0..k-1]: chunk index (< k for data chunk, k..k+m-1 for parity chunk r=id-k).
 * rx_flat: k * chunk_bytes received chunks; out_data_flat: k * chunk_bytes recovered data.
 * Returns 0 on success, -1 on singular/invalid input.
 */
int ofdm_gf256_decode(
    const uint8_t *rx_flat,
    const int *pkt_ids,
    int k,
    int m,
    int chunk_bytes,
    uint8_t *out_data_flat
) {
    init_tables();
    if (k < 1 || m < 1 || k > 128 || k + m > 255 || chunk_bytes < 1) {
        return -1;
    }

    int rc = -1;
    size_t kk = (size_t)k * (size_t)k;
    uint8_t *gf_scratch = (uint8_t *)calloc(kk * 2u, 1u);
    if (!gf_scratch) {
        return -1;
    }
    uint8_t *mat = gf_scratch;
    uint8_t *inv = gf_scratch + kk;

    for (int i = 0; i < k; ++i) {
        int id = pkt_ids[i];
        if (id < 0 || id >= k + m) {
            goto gf_cleanup;
        }
        inv[i * k + i] = 1;
        if (id < k) {
            mat[i * k + id] = 1;
        } else {
            int r = id - k;
            for (int c = 0; c < k; ++c) {
                mat[i * k + c] = g_gf_inv[(uint8_t)(r ^ (m + c))];
            }
        }
    }

    /* Gauss-Jordan elimination in GF(256) */
    for (int col = 0; col < k; ++col) {
        int piv = -1;
        for (int row = col; row < k; ++row) {
            if (mat[row * k + col] != 0) {
                piv = row;
                break;
            }
        }
        if (piv < 0) {
            goto gf_cleanup;
        }
        if (piv != col) {
            for (int j = 0; j < k; ++j) {
                uint8_t t1 = mat[col * k + j]; mat[col * k + j] = mat[piv * k + j]; mat[piv * k + j] = t1;
                uint8_t t2 = inv[col * k + j]; inv[col * k + j] = inv[piv * k + j]; inv[piv * k + j] = t2;
            }
        }
        uint8_t scale = g_gf_inv[mat[col * k + col]];
        if (scale != 1) {
            for (int j = 0; j < k; ++j) {
                mat[col * k + j] = gf_mul(mat[col * k + j], scale);
                inv[col * k + j] = gf_mul(inv[col * k + j], scale);
            }
        }
        for (int row = 0; row < k; ++row) {
            if (row == col || mat[row * k + col] == 0) {
                continue;
            }
            uint8_t factor = mat[row * k + col];
            for (int j = 0; j < k; ++j) {
                mat[row * k + j] ^= gf_mul(factor, mat[col * k + j]);
                inv[row * k + j] ^= gf_mul(factor, inv[col * k + j]);
            }
        }
    }

    /* Reconstruct missing data chunks; copy already-present systematic data chunks directly */
    uint8_t has_sys[128];
    memset(has_sys, 0, (size_t)k);
    for (int i = 0; i < k; ++i) {
        if (pkt_ids[i] < k) {
            int id = pkt_ids[i];
            has_sys[id] = 1;
            memcpy(
                out_data_flat + (size_t)id * (size_t)chunk_bytes,
                rx_flat + (size_t)i * (size_t)chunk_bytes,
                (size_t)chunk_bytes
            );
        }
    }
    for (int d = 0; d < k; ++d) {
        if (has_sys[d]) {
            continue;
        }
        uint8_t *dst = out_data_flat + (size_t)d * (size_t)chunk_bytes;
        memset(dst, 0, (size_t)chunk_bytes);
        for (int i = 0; i < k; ++i) {
            uint8_t coef = inv[d * k + i];
            if (coef == 0) {
                continue;
            }
            int lcoef = (int)g_gf_log[coef];
            const uint8_t *src = rx_flat + (size_t)i * (size_t)chunk_bytes;
            for (int b = 0; b < chunk_bytes; ++b) {
                uint8_t v = src[b];
                if (v) {
                    dst[b] ^= g_gf_exp[lcoef + (int)g_gf_log[v]];
                }
            }
        }
    }
    rc = 0;

gf_cleanup:
    free(gf_scratch);
    return rc;
}
