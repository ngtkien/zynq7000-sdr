/* vidrx — UDP video receiver speaking the VID1 protocol (see vidtx.c).
 *
 * Reassembles fixed-size-header datagrams into RGB24 frames, verifies the
 * per-fragment CRC-32, expires frames that fall too far behind the stream,
 * and optionally writes completed frames as frame_<frame_id>.rgb24.
 *
 * Usage: vidrx [--port 5001] [--outdir vrx] [--duration SEC] [--window 8]
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <math.h>
#include <time.h>
#include <unistd.h>
#include <poll.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <netinet/in.h>

#include "crc32.h"

#define VID1_HEADER_LEN 26
#define DEFAULT_PORT 5001
#define DEFAULT_WINDOW 8
#define MAX_WINDOW 64
#define RXBUF_SIZE 65536
#define RCVBUF_BYTES (4 * 1024 * 1024)
#define MAX_FRAME_BYTES (16u * 1024u * 1024u)
#define MAX_FRAGS_PER_FRAME 16384u
#define MAX_TOTAL_BYTES (64u * 1024u * 1024u)

typedef struct {
    int in_use;
    int complete;
    uint32_t frame_id;
    uint16_t frag_count;
    uint64_t timestamp_us;
    uint8_t *state;       /* 0 = missing, 1 = valid, 2 = crc mismatch */
    uint8_t **fragments;
    uint16_t *lens;
    uint32_t valid_count;
    uint32_t corrupt_count;
    uint64_t valid_bytes;
    size_t meta_bytes;
} frame_slot;

typedef struct {
    uint64_t fragments_received;
    uint64_t fragments_valid;
    uint64_t fragments_duplicate;
    uint64_t crc_mismatch;
    uint64_t malformed;
    uint64_t inconsistent;
    uint64_t too_late;
    uint64_t unexpected_sender;
    uint64_t frames_seen;
    uint64_t complete;
    uint64_t incomplete;
    uint64_t terminal_slots;
    uint64_t terminal_missing;
    uint64_t terminal_corrupt;
    uint64_t payload_bytes;
    uint64_t complete_bytes;
    uint64_t wire_bytes;
    uint64_t write_errors;
    uint64_t interval_complete;
    uint64_t interval_payload_bytes;
    double first_completion;
    double last_completion;
    double prev_interval;
    double jitter_sum;
    uint64_t jitter_count;
    int have_last_completion;
    int have_prev_interval;
} rx_stats;

typedef struct {
    frame_slot *slots;
    size_t slot_count;
    size_t total_bytes;
    uint32_t window;
    int have_max_frame_id;
    uint32_t max_frame_id;
    int have_peer;
    struct sockaddr_in peer_addr;
    const char *outdir;
    rx_stats stats;
} rx_ctx;

static double now_monotonic(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static uint16_t get_u16be(const uint8_t *p)
{
    return (uint16_t)((p[0] << 8) | p[1]);
}

static uint32_t get_u32be(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) |
           ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) |
           (uint32_t)p[3];
}

static uint64_t get_u64be(const uint8_t *p)
{
    uint64_t v = 0;
    for (int i = 0; i < 8; i++)
        v = (v << 8) | p[i];
    return v;
}

/* Signed distance a-b in frame-id sequence space, with uint32 wraparound. */
static int64_t frame_delta(uint32_t a, uint32_t b)
{
    uint32_t diff = a - b;
    if (diff < 0x80000000u)
        return (int64_t)diff;
    return (int64_t)diff - 4294967296LL;
}

static void release_fragment_storage(rx_ctx *ctx, frame_slot *slot)
{
    if (slot->fragments) {
        for (uint32_t i = 0; i < slot->frag_count; i++)
            free(slot->fragments[i]);
    }
    free(slot->fragments);
    free(slot->state);
    free(slot->lens);
    slot->fragments = NULL;
    slot->state = NULL;
    slot->lens = NULL;
    size_t used = (size_t)slot->valid_bytes + slot->meta_bytes;
    ctx->total_bytes = ctx->total_bytes >= used ? ctx->total_bytes - used : 0;
    slot->valid_bytes = 0;
    slot->meta_bytes = 0;
}

static void slot_clear(rx_ctx *ctx, frame_slot *slot)
{
    release_fragment_storage(ctx, slot);
    memset(slot, 0, sizeof(*slot));
}

/* Returns 0 on success, -1 on allocation failure, -2 when memory caps forbid the slot. */
static int slot_init(rx_ctx *ctx, frame_slot *slot, uint32_t frame_id,
                     uint16_t frag_count, uint64_t timestamp_us)
{
    memset(slot, 0, sizeof(*slot));
    size_t per_frag = sizeof(*slot->state) + sizeof(*slot->fragments) + sizeof(*slot->lens);
    if ((uint32_t)frag_count > MAX_FRAGS_PER_FRAME)
        return -2;
    size_t meta_bytes = (size_t)frag_count * per_frag;
    if (meta_bytes > MAX_FRAME_BYTES ||
        ctx->total_bytes > MAX_TOTAL_BYTES ||
        meta_bytes > MAX_TOTAL_BYTES - ctx->total_bytes) {
        return -2;
    }
    slot->state = calloc(frag_count, sizeof(*slot->state));
    slot->fragments = calloc(frag_count, sizeof(*slot->fragments));
    slot->lens = calloc(frag_count, sizeof(*slot->lens));
    if (!slot->state || !slot->fragments || !slot->lens) {
        slot_clear(ctx, slot);
        return -1;
    }
    slot->in_use = 1;
    slot->frame_id = frame_id;
    slot->frag_count = frag_count;
    slot->timestamp_us = timestamp_us;
    slot->meta_bytes = meta_bytes;
    ctx->total_bytes += meta_bytes;
    return 0;
}

static void note_completion(rx_stats *stats, double now)
{
    if (!stats->have_last_completion) {
        stats->first_completion = now;
        stats->last_completion = now;
        stats->have_last_completion = 1;
        return;
    }

    double interval = now - stats->last_completion;
    if (stats->have_prev_interval) {
        double diff = interval > stats->prev_interval ?
                      interval - stats->prev_interval :
                      stats->prev_interval - interval;
        stats->jitter_sum += diff;
        stats->jitter_count++;
    }
    stats->prev_interval = interval;
    stats->have_prev_interval = 1;
    stats->last_completion = now;
}

static void account_incomplete(frame_slot *slot, rx_stats *stats)
{
    uint32_t occupied = slot->valid_count + slot->corrupt_count;
    uint32_t missing = occupied < slot->frag_count ?
                       (uint32_t)slot->frag_count - occupied : 0;

    stats->incomplete++;
    stats->terminal_slots += slot->frag_count;
    stats->terminal_missing += missing;
    stats->terminal_corrupt += slot->corrupt_count;
}

static void expire_slot(rx_ctx *ctx, frame_slot *slot)
{
    if (!slot->in_use)
        return;
    if (!slot->complete)
        account_incomplete(slot, &ctx->stats);
    slot_clear(ctx, slot);
}

static void expire_ahead(rx_ctx *ctx, uint32_t new_frame_id)
{
    for (size_t i = 0; i < ctx->slot_count; i++) {
        frame_slot *slot = &ctx->slots[i];
        if (!slot->in_use)
            continue;
        if (frame_delta(new_frame_id, slot->frame_id) > (int64_t)ctx->window)
            expire_slot(ctx, slot);
    }
}

static void expire_all(rx_ctx *ctx)
{
    for (size_t i = 0; i < ctx->slot_count; i++)
        expire_slot(ctx, &ctx->slots[i]);
}

static unsigned pending_count(const rx_ctx *ctx)
{
    unsigned n = 0;
    for (size_t i = 0; i < ctx->slot_count; i++) {
        if (ctx->slots[i].in_use && !ctx->slots[i].complete)
            n++;
    }
    return n;
}

static void write_complete_frame(rx_ctx *ctx, frame_slot *slot, double now)
{
    uint64_t total = 0;
    for (uint32_t i = 0; i < slot->frag_count; i++)
        total += slot->lens[i];

    char outpath[4096];
    int plen = snprintf(outpath, sizeof(outpath), "%s/frame_%08u.rgb24",
                        ctx->outdir, slot->frame_id);
    if (plen < 0 || (size_t)plen >= sizeof(outpath)) {
        fprintf(stderr, "cannot format output path for frame %u\n", slot->frame_id);
        ctx->stats.write_errors++;
    } else {
        FILE *f = fopen(outpath, "wb");
        if (!f) {
            fprintf(stderr, "cannot open %s: %s\n", outpath, strerror(errno));
            ctx->stats.write_errors++;
        } else {
            int write_error = 0;
            for (uint32_t i = 0; i < slot->frag_count; i++) {
                if (slot->lens[i] == 0)
                    continue;
                if (fwrite(slot->fragments[i], 1, slot->lens[i], f) != slot->lens[i]) {
                    write_error = 1;
                    break;
                }
            }
            if (fclose(f) != 0)
                write_error = 1;
            if (write_error) {
                fprintf(stderr, "error writing %s: %s\n", outpath, strerror(errno));
                ctx->stats.write_errors++;
            }
        }
    }

    ctx->stats.complete++;
    ctx->stats.interval_complete++;
    ctx->stats.terminal_slots += slot->frag_count;
    ctx->stats.complete_bytes += total;
    note_completion(&ctx->stats, now);

    release_fragment_storage(ctx, slot);
    slot->valid_count = 0;
    slot->corrupt_count = 0;
    slot->complete = 1;
}

static void handle_valid_fragment(rx_ctx *ctx, frame_slot *slot,
                                  uint16_t frag_id, const uint8_t *payload,
                                  uint16_t payload_len, double now, int *fatal)
{
    rx_stats *stats = &ctx->stats;

    if (slot->complete) {
        stats->fragments_duplicate++;
        return;
    }
    if (slot->state[frag_id] == 1) {
        stats->fragments_duplicate++;
        return;
    }
    if (slot->valid_bytes + payload_len > MAX_FRAME_BYTES) {
        fprintf(stderr, "frame %u exceeds the %u byte safety limit; dropping fragment\n",
                slot->frame_id, MAX_FRAME_BYTES);
        stats->malformed++;
        return;
    }
    if (ctx->total_bytes > MAX_TOTAL_BYTES ||
        (size_t)payload_len > MAX_TOTAL_BYTES - ctx->total_bytes) {
        fprintf(stderr, "receiver buffer exceeds the %u byte safety limit; dropping fragment\n",
                MAX_TOTAL_BYTES);
        stats->malformed++;
        return;
    }

    uint8_t *copy = NULL;
    if (payload_len > 0) {
        copy = malloc(payload_len);
        if (!copy) {
            fprintf(stderr, "out of memory while storing frame %u\n", slot->frame_id);
            *fatal = 1;
            return;
        }
        memcpy(copy, payload, payload_len);
    }

    if (slot->state[frag_id] == 2)
        slot->corrupt_count--;
    slot->state[frag_id] = 1;
    slot->fragments[frag_id] = copy;
    slot->lens[frag_id] = payload_len;
    slot->valid_count++;
    slot->valid_bytes += payload_len;
    ctx->total_bytes += payload_len;
    stats->fragments_valid++;
    stats->payload_bytes += payload_len;
    stats->interval_payload_bytes += payload_len;

    if (slot->valid_count == slot->frag_count)
        write_complete_frame(ctx, slot, now);
}

static int same_sender(const struct sockaddr_in *a, const struct sockaddr_in *b)
{
    return a->sin_family == b->sin_family &&
           a->sin_addr.s_addr == b->sin_addr.s_addr &&
           a->sin_port == b->sin_port;
}

static void handle_datagram(rx_ctx *ctx, const uint8_t *buf, size_t len,
                            const struct sockaddr_in *src_addr,
                            double now, int *eof, int *fatal)
{
    rx_stats *stats = &ctx->stats;

    if (ctx->have_peer && !same_sender(&ctx->peer_addr, src_addr)) {
        stats->unexpected_sender++;
        return;
    }

    stats->wire_bytes += len;

    if (len < VID1_HEADER_LEN) {
        stats->malformed++;
        return;
    }
    if (memcmp(buf, "VID1", 4) != 0) {
        stats->malformed++;
        return;
    }

    uint32_t frame_id = get_u32be(buf + 4);
    uint16_t frag_id = get_u16be(buf + 8);
    uint16_t frag_count = get_u16be(buf + 10);
    uint64_t timestamp_us = get_u64be(buf + 12);
    uint16_t payload_len = get_u16be(buf + 20);
    uint32_t want_crc = get_u32be(buf + 22);

    if ((uint64_t)payload_len + VID1_HEADER_LEN != (uint64_t)len) {
        stats->malformed++;
        return;
    }

    if (frag_count == 0) {
        if (payload_len == 0) {
            if (!ctx->have_peer) {
                stats->unexpected_sender++;
                return;
            }
            *eof = 1;
        } else {
            stats->malformed++;
        }
        return;
    }
    if (frag_id >= frag_count || (uint32_t)frag_count > MAX_FRAGS_PER_FRAME) {
        stats->malformed++;
        return;
    }

    if (!ctx->have_peer) {
        ctx->peer_addr = *src_addr;
        ctx->have_peer = 1;
    }

    stats->fragments_received++;

    int64_t delta_to_max = 0;
    if (ctx->have_max_frame_id) {
        delta_to_max = frame_delta(frame_id, ctx->max_frame_id);
        if (delta_to_max < -(int64_t)ctx->window) {
            stats->too_late++;
            return;
        }
    }
    if (!ctx->have_max_frame_id || delta_to_max > 0) {
        ctx->max_frame_id = frame_id;
        ctx->have_max_frame_id = 1;
    }

    expire_ahead(ctx, frame_id);

    size_t index = (size_t)(frame_id % (uint32_t)ctx->slot_count);
    frame_slot *slot = &ctx->slots[index];
    if (slot->in_use && slot->frame_id != frame_id) {
        /* Should not happen for in-window traffic; expire defensively. */
        expire_slot(ctx, slot);
    }
    if (!slot->in_use) {
        int sret = slot_init(ctx, slot, frame_id, frag_count, timestamp_us);
        if (sret == -2) {
            fprintf(stderr, "frame %u exceeds receiver memory limit; dropping fragment\n",
                    frame_id);
            stats->malformed++;
            return;
        }
        if (sret != 0) {
            fprintf(stderr, "out of memory while allocating frame %u\n", frame_id);
            *fatal = 1;
            return;
        }
        stats->frames_seen++;
    } else if (slot->frag_count != frag_count) {
        stats->inconsistent++;
        return;
    }

    const uint8_t *payload = buf + VID1_HEADER_LEN;
    uint32_t got_crc = crc32_compute(payload, payload_len);
    if (got_crc != want_crc) {
        stats->crc_mismatch++;
        if (!slot->complete && slot->state[frag_id] == 0) {
            slot->state[frag_id] = 2;
            slot->corrupt_count++;
        } else {
            stats->fragments_duplicate++;
        }
        return;
    }

    handle_valid_fragment(ctx, slot, frag_id, payload, payload_len, now, fatal);
}

static double loss_pct(const rx_stats *stats)
{
    return stats->terminal_slots == 0 ? 0.0 :
           (double)stats->terminal_missing * 100.0 / (double)stats->terminal_slots;
}

static double corrupt_pct(const rx_stats *stats)
{
    return stats->terminal_slots == 0 ? 0.0 :
           (double)stats->terminal_corrupt * 100.0 / (double)stats->terminal_slots;
}

static double mean_jitter_ms(const rx_stats *stats)
{
    return stats->jitter_count == 0 ? 0.0 :
           stats->jitter_sum * 1000.0 / (double)stats->jitter_count;
}

static void print_periodic_stats(const rx_ctx *ctx, double elapsed,
                                 double interval)
{
    const rx_stats *stats = &ctx->stats;
    double fps = interval > 0.0 ? (double)stats->interval_complete / interval : 0.0;
    double bitrate = interval > 0.0 ?
                     (double)stats->interval_payload_bytes * 8.0 / interval / 1e6 : 0.0;

    printf("stats: t=%.1fs fps=%.2f complete=%llu incomplete=%llu pending=%u "
           "loss=%.2f%% corrupt=%.2f%% crc_mismatch=%llu bitrate=%.2fMbps jitter=%.2fms\n",
           elapsed, fps,
           (unsigned long long)stats->complete,
           (unsigned long long)stats->incomplete,
           pending_count(ctx), loss_pct(stats), corrupt_pct(stats),
           (unsigned long long)stats->crc_mismatch,
           bitrate, mean_jitter_ms(stats));
    fflush(stdout);
}

static double average_completion_fps(const rx_stats *stats, double elapsed)
{
    if (stats->complete > 1) {
        double span = stats->last_completion - stats->first_completion;
        if (span > 0.0)
            return (double)(stats->complete - 1) / span;
    }
    return elapsed > 0.0 ? (double)stats->complete / elapsed : 0.0;
}

static void print_final_stats(const rx_ctx *ctx, double elapsed, int eof)
{
    const rx_stats *stats = &ctx->stats;
    double avg_fps = average_completion_fps(stats, elapsed);
    double bitrate = elapsed > 0.0 ?
                     (double)stats->payload_bytes * 8.0 / elapsed / 1e6 : 0.0;

    printf("final: elapsed=%.3fs eof=%d frames_seen=%llu complete=%llu incomplete=%llu "
           "fragments_received=%llu valid=%llu duplicate=%llu crc_mismatch=%llu "
           "malformed=%llu inconsistent=%llu too_late=%llu unexpected_sender=%llu "
           "missing_fragments=%llu corrupt_fragments=%llu loss=%.2f%% corrupt=%.2f%% "
           "payload_bytes=%llu complete_bytes=%llu wire_bytes=%llu avg_bitrate=%.2fMbps "
           "avg_fps=%.2f mean_jitter=%.2fms write_errors=%llu\n",
           elapsed, eof,
           (unsigned long long)stats->frames_seen,
           (unsigned long long)stats->complete,
           (unsigned long long)stats->incomplete,
           (unsigned long long)stats->fragments_received,
           (unsigned long long)stats->fragments_valid,
           (unsigned long long)stats->fragments_duplicate,
           (unsigned long long)stats->crc_mismatch,
           (unsigned long long)stats->malformed,
           (unsigned long long)stats->inconsistent,
           (unsigned long long)stats->too_late,
           (unsigned long long)stats->unexpected_sender,
           (unsigned long long)stats->terminal_missing,
           (unsigned long long)stats->terminal_corrupt,
           loss_pct(stats), corrupt_pct(stats),
           (unsigned long long)stats->payload_bytes,
           (unsigned long long)stats->complete_bytes,
           (unsigned long long)stats->wire_bytes,
           bitrate, avg_fps, mean_jitter_ms(stats),
           (unsigned long long)stats->write_errors);
    fflush(stdout);
}

static int parse_long_arg(const char *s, long min, long max, long *out)
{
    char *end = NULL;
    long v;

    if (s[0] == '\0')
        return -1;
    errno = 0;
    v = strtol(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v < min || v > max)
        return -1;
    *out = v;
    return 0;
}

static int parse_double_arg(const char *s, double min, double max, double *out)
{
    char *end = NULL;
    double v;

    if (s[0] == '\0')
        return -1;
    errno = 0;
    v = strtod(s, &end);
    if (errno != 0 || end == s || *end != '\0' || !isfinite(v) || v < min || v > max)
        return -1;
    *out = v;
    return 0;
}

static void usage(const char *prog)
{
    fprintf(stderr,
            "usage: %s [--port 5001] [--outdir vrx] [--duration SEC] [--window 8]\n",
            prog);
}

int main(int argc, char **argv)
{
    int port = DEFAULT_PORT;
    const char *outdir = "vrx";
    double duration = 0.0;
    long window = DEFAULT_WINDOW;

    for (int i = 1; i < argc; i++) {
        long vlong;
        double vdouble;

        if (strcmp(argv[i], "--port") == 0) {
            if (++i >= argc || parse_long_arg(argv[i], 1, 65535, &vlong) != 0) {
                fprintf(stderr, "invalid or missing --port\n");
                usage(argv[0]);
                return 2;
            }
            port = (int)vlong;
        } else if (strcmp(argv[i], "--outdir") == 0) {
            if (++i >= argc || argv[i][0] == '\0') {
                fprintf(stderr, "invalid or missing --outdir\n");
                usage(argv[0]);
                return 2;
            }
            outdir = argv[i];
        } else if (strcmp(argv[i], "--duration") == 0) {
            if (++i >= argc || parse_double_arg(argv[i], 0.0, 86400.0, &vdouble) != 0) {
                fprintf(stderr, "invalid or missing --duration\n");
                usage(argv[0]);
                return 2;
            }
            duration = vdouble;
        } else if (strcmp(argv[i], "--window") == 0) {
            if (++i >= argc || parse_long_arg(argv[i], 1, MAX_WINDOW, &vlong) != 0) {
                fprintf(stderr, "invalid or missing --window (1..%d)\n", MAX_WINDOW);
                usage(argv[0]);
                return 2;
            }
            window = vlong;
        } else {
            usage(argv[0]);
            return 2;
        }
    }

    struct stat st;
    if (stat(outdir, &st) != 0) {
        if (mkdir(outdir, 0755) != 0) {
            fprintf(stderr, "cannot create outdir %s: %s\n", outdir, strerror(errno));
            return 1;
        }
    } else if (!S_ISDIR(st.st_mode)) {
        fprintf(stderr, "outdir %s exists and is not a directory\n", outdir);
        return 1;
    }

    int srv = socket(AF_INET, SOCK_DGRAM, 0);
    if (srv < 0) {
        perror("socket");
        return 1;
    }
    int one = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    int rcvbuf = RCVBUF_BYTES;
    if (setsockopt(srv, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf)) != 0)
        fprintf(stderr, "warning: cannot enlarge UDP receive buffer: %s\n", strerror(errno));
    int flags = fcntl(srv, F_GETFL, 0);
    if (flags < 0 || fcntl(srv, F_SETFL, flags | O_NONBLOCK) != 0) {
        perror("fcntl O_NONBLOCK");
        close(srv);
        return 1;
    }
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);
    if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        perror("bind");
        close(srv);
        return 1;
    }

    rx_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.window = (uint32_t)window;
    ctx.slot_count = (size_t)window + 2u;
    ctx.outdir = outdir;
    ctx.slots = calloc(ctx.slot_count, sizeof(*ctx.slots));
    uint8_t *buf = malloc(RXBUF_SIZE);
    if (!ctx.slots || !buf) {
        fprintf(stderr, "out of memory\n");
        free(ctx.slots);
        free(buf);
        close(srv);
        return 1;
    }

    printf("vidrx listening on :%d, writing to %s/, window %ld\n",
           port, outdir, window);
    fflush(stdout);

    double t_start = now_monotonic();
    double deadline = duration > 0.0 ? t_start + duration : 0.0;
    double next_stats = t_start + 1.0;
    double last_stats_at = t_start;
    int eof = 0;
    int fatal = 0;

    while (!eof && !fatal) {
        double now = now_monotonic();
        if (duration > 0.0 && now >= deadline)
            break;

        double wake = next_stats;
        if (duration > 0.0 && deadline < wake)
            wake = deadline;
        double wait = wake - now;
        int timeout_ms = 0;
        if (wait > 0.0) {
            timeout_ms = (int)(wait * 1000.0 + 0.999999);
            if (timeout_ms < 1)
                timeout_ms = 1;
        }

        struct pollfd pfd;
        pfd.fd = srv;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, timeout_ms);
        if (pr < 0) {
            if (errno == EINTR)
                continue;
            perror("poll");
            fatal = 1;
            break;
        }
        if (pr > 0 && (pfd.revents & POLLIN) != 0) {
            /* Drain the ready datagrams before polling again. UDP receive
             * buffers are small compared with a one-frame burst, so avoiding
             * one poll() per datagram materially reduces loopback loss.
             */
            for (int budget = 0; budget < 512 && !eof && !fatal; budget++) {
                struct sockaddr_in src_addr;
                socklen_t src_len = sizeof(src_addr);
                ssize_t n = recvfrom(srv, buf, RXBUF_SIZE, 0,
                                     (struct sockaddr *)&src_addr, &src_len);
                if (n < 0) {
                    if (errno == EINTR)
                        continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK)
                        break;
                    perror("recvfrom");
                    fatal = 1;
                    break;
                }
                if (src_len < (socklen_t)sizeof(src_addr) ||
                    src_addr.sin_family != AF_INET) {
                    ctx.stats.unexpected_sender++;
                    continue;
                }
                handle_datagram(&ctx, buf, (size_t)n, &src_addr,
                                now_monotonic(), &eof, &fatal);
            }
        } else if (pr > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) {
            fprintf(stderr, "socket error reported by poll\n");
            fatal = 1;
        }

        now = now_monotonic();
        if (now >= next_stats) {
            double interval = now - last_stats_at;
            print_periodic_stats(&ctx, now - t_start, interval);
            ctx.stats.interval_complete = 0;
            ctx.stats.interval_payload_bytes = 0;
            last_stats_at = now;
            while (next_stats <= now)
                next_stats += 1.0;
        }
    }

    expire_all(&ctx);
    print_final_stats(&ctx, now_monotonic() - t_start, eof);

    for (size_t i = 0; i < ctx.slot_count; i++)
        slot_clear(&ctx, &ctx.slots[i]);
    free(ctx.slots);
    free(buf);
    close(srv);
    return fatal ? 1 : 0;
}
