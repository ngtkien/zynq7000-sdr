/* vidtx — UDP synthetic-video sender speaking the VID1 protocol.
 *
 * Protocol (all integers big-endian):
 *   magic        4 bytes  "VID1"
 *   frame_id     4 bytes  unsigned frame counter
 *   frag_id      2 bytes  zero-based fragment index
 *   frag_count   2 bytes  fragment count in this frame (0 = end of stream)
 *   timestamp_us 8 bytes  sender CLOCK_REALTIME microseconds at frame capture
 *   payload_len  2 bytes  payload bytes in this datagram
 *   crc32        4 bytes  zlib-compatible CRC-32 of the payload
 *   payload      payload_len bytes
 *
 * Usage: vidtx <dest-ip> [--port 5001] [--fps 15] [--width 320]
 *              [--height 240] [--mtu 1400] [--frames N] [--loss PCT]
 *              [--corrupt PCT] [--rate KBPS] [--seed N]
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <time.h>
#include <signal.h>
#include <unistd.h>
#include <netdb.h>
#include <sys/socket.h>
#include <sys/types.h>

#include "crc32.h"

#define VID1_HEADER_LEN 26
#define DEFAULT_PORT 5001
#define DEFAULT_MTU 1400
#define MAX_MTU 65481  /* 65507 bytes of UDP payload minus the VID1 header */

static volatile sig_atomic_t stop_requested = 0;

static void request_stop(int sig)
{
    (void)sig;
    stop_requested = 1;
}

static double now_monotonic(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static uint64_t now_realtime_us(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
}

static void sleep_until(double deadline)
{
    while (!stop_requested) {
        double now = now_monotonic();
        double dt = deadline - now;
        if (dt <= 0.0)
            break;
        struct timespec ts;
        ts.tv_sec = (time_t)dt;
        ts.tv_nsec = (long)((dt - (double)ts.tv_sec) * 1e9);
        if (nanosleep(&ts, NULL) != 0 && errno != EINTR)
            break;
    }
}

static void put_u16be(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

static void put_u32be(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static void put_u64be(uint8_t *p, uint64_t v)
{
    for (int i = 0; i < 8; i++)
        p[i] = (uint8_t)(v >> (56 - i*8));
}

static double random_pct(void)
{
    return (double)rand() * 100.0 / ((double)RAND_MAX + 1.0);
}

/* Deterministic RGB24 test pattern documented in README.md. The arithmetic
 * is deliberately integer-only and wraps as uint32 so the host checker can
 * regenerate the exact same bytes.
 */
static void generate_pattern(uint8_t *frame, int width, int height,
                             uint32_t frame_id, uint32_t seed)
{
    static const uint8_t colors[8][3] = {
        {255, 0, 0},       /* red */
        {0, 255, 0},       /* green */
        {0, 0, 255},       /* blue */
        {255, 255, 0},     /* yellow */
        {0, 255, 255},     /* cyan */
        {255, 0, 255},     /* magenta */
        {255, 255, 255},   /* white */
        {0, 0, 0}          /* black */
    };

    for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
            uint32_t xs = (uint32_t)x + 2u * frame_id + seed;
            unsigned band = (unsigned)((xs / 32u) % 8u);
            uint32_t shade = ((uint32_t)x * 3u + (uint32_t)y * 5u +
                              frame_id * 7u + seed * 11u) & 0x3fu;
            uint8_t *px = frame + ((size_t)y * (size_t)width + (size_t)x) * 3u;

            for (int c = 0; c < 3; c++) {
                uint8_t base = colors[band][c];
                px[c] = base == 255 ? (uint8_t)(255u - shade) : (uint8_t)shade;
            }

            /* Binary frame counter: 32 one-pixel-wide bit cells at (4,4),
             * MSB first, eight pixels tall. White is one, black is zero.
             */
            if (x >= 4 && x < 36 && y >= 4 && y < 12) {
                unsigned bit_index = (unsigned)(x - 4);
                uint8_t v = (frame_id & (0x80000000u >> bit_index)) != 0 ? 255 : 0;
                px[0] = v;
                px[1] = v;
                px[2] = v;
            }
        }
    }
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

static int parse_ull_arg(const char *s, unsigned long long max,
                         unsigned long long *out)
{
    char *end = NULL;
    unsigned long long v;

    if (s[0] == '\0' || s[0] == '-')
        return -1;
    errno = 0;
    v = strtoull(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v > max)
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
            "usage: %s <dest-ip> [--port 5001] [--fps 15] [--width 320]\n"
            "                 [--height 240] [--mtu 1400] [--frames N]\n"
            "                 [--loss PCT] [--corrupt PCT] [--rate KBPS] [--seed N]\n",
            prog);
}

int main(int argc, char **argv)
{
    int port = DEFAULT_PORT;
    double fps = 15.0;
    long width = 320;
    long height = 240;
    long mtu = DEFAULT_MTU;
    unsigned long long frame_limit = 0;
    double loss_pct = 0.0;
    double corrupt_pct = 0.0;
    double rate_kbps = 0.0;
    unsigned long long seed_ull = 0;
    const char *dest = NULL;

    for (int i = 1; i < argc; i++) {
        const char *badopt = NULL;
        long vlong;
        double vdouble;
        unsigned long long vull;

        if (strcmp(argv[i], "--port") == 0) {
            if (++i >= argc) { badopt = "--port"; goto bad_usage; }
            if (parse_long_arg(argv[i], 1, 65535, &vlong) != 0) {
                fprintf(stderr, "invalid --port '%s'\n", argv[i]);
                return 2;
            }
            port = (int)vlong;
        } else if (strcmp(argv[i], "--fps") == 0) {
            if (++i >= argc) { badopt = "--fps"; goto bad_usage; }
            if (parse_double_arg(argv[i], 0.001, 1000.0, &vdouble) != 0) {
                fprintf(stderr, "invalid --fps '%s'\n", argv[i]);
                return 2;
            }
            fps = vdouble;
        } else if (strcmp(argv[i], "--width") == 0) {
            if (++i >= argc) { badopt = "--width"; goto bad_usage; }
            if (parse_long_arg(argv[i], 1, 65535, &vlong) != 0) {
                fprintf(stderr, "invalid --width '%s'\n", argv[i]);
                return 2;
            }
            width = vlong;
        } else if (strcmp(argv[i], "--height") == 0) {
            if (++i >= argc) { badopt = "--height"; goto bad_usage; }
            if (parse_long_arg(argv[i], 1, 65535, &vlong) != 0) {
                fprintf(stderr, "invalid --height '%s'\n", argv[i]);
                return 2;
            }
            height = vlong;
        } else if (strcmp(argv[i], "--mtu") == 0) {
            if (++i >= argc) { badopt = "--mtu"; goto bad_usage; }
            if (parse_long_arg(argv[i], 1, MAX_MTU, &vlong) != 0) {
                fprintf(stderr, "invalid --mtu '%s'\n", argv[i]);
                return 2;
            }
            mtu = vlong;
        } else if (strcmp(argv[i], "--frames") == 0) {
            if (++i >= argc) { badopt = "--frames"; goto bad_usage; }
            if (parse_ull_arg(argv[i], ULLONG_MAX, &vull) != 0) {
                fprintf(stderr, "invalid --frames '%s'\n", argv[i]);
                return 2;
            }
            frame_limit = vull;
        } else if (strcmp(argv[i], "--loss") == 0) {
            if (++i >= argc) { badopt = "--loss"; goto bad_usage; }
            if (parse_double_arg(argv[i], 0.0, 100.0, &vdouble) != 0) {
                fprintf(stderr, "invalid --loss '%s'\n", argv[i]);
                return 2;
            }
            loss_pct = vdouble;
        } else if (strcmp(argv[i], "--corrupt") == 0) {
            if (++i >= argc) { badopt = "--corrupt"; goto bad_usage; }
            if (parse_double_arg(argv[i], 0.0, 100.0, &vdouble) != 0) {
                fprintf(stderr, "invalid --corrupt '%s'\n", argv[i]);
                return 2;
            }
            corrupt_pct = vdouble;
        } else if (strcmp(argv[i], "--rate") == 0) {
            if (++i >= argc) { badopt = "--rate"; goto bad_usage; }
            if (parse_double_arg(argv[i], 0.0, 10000000.0, &vdouble) != 0) {
                fprintf(stderr, "invalid --rate '%s'\n", argv[i]);
                return 2;
            }
            rate_kbps = vdouble;
        } else if (strcmp(argv[i], "--seed") == 0) {
            if (++i >= argc) { badopt = "--seed"; goto bad_usage; }
            if (parse_ull_arg(argv[i], 0xffffffffULL, &vull) != 0) {
                fprintf(stderr, "invalid --seed '%s'\n", argv[i]);
                return 2;
            }
            seed_ull = vull;
        } else if (argv[i][0] == '-' || dest) {
            usage(argv[0]);
            return 2;
        } else {
            dest = argv[i];
        }
        continue;

bad_usage:
        fprintf(stderr, "%s needs an argument\n", badopt);
        usage(argv[0]);
        return 2;
    }
    if (!dest) {
        usage(argv[0]);
        return 2;
    }

    uint64_t frame_size64 = (uint64_t)width * (uint64_t)height * 3u;
    uint64_t frag_count64 = (frame_size64 + (uint64_t)mtu - 1u) / (uint64_t)mtu;
    if (frame_size64 == 0 || frame_size64 > (uint64_t)SIZE_MAX ||
        frag_count64 == 0 || frag_count64 > 65535u) {
        fprintf(stderr, "frame geometry %ldx%ld with --mtu %ld cannot be represented\n",
                width, height, mtu);
        return 2;
    }
    size_t frame_size = (size_t)frame_size64;
    uint16_t frag_count = (uint16_t)frag_count64;
    uint32_t seed = (uint32_t)seed_ull;

    char portstr[16];
    snprintf(portstr, sizeof(portstr), "%d", port);
    struct addrinfo hints = {0}, *res = NULL;
    hints.ai_family = AF_INET;  /* vidrx currently binds an IPv4 UDP socket */
    hints.ai_socktype = SOCK_DGRAM;
    int err = getaddrinfo(dest, portstr, &hints, &res);
    if (err != 0) {
        fprintf(stderr, "getaddrinfo: %s\n", gai_strerror(err));
        return 1;
    }
    int sock = -1;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        sock = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (sock < 0) continue;
        if (connect(sock, ai->ai_addr, ai->ai_addrlen) == 0) break;
        close(sock);
        sock = -1;
    }
    freeaddrinfo(res);
    if (sock < 0) {
        fprintf(stderr, "connect to %s:%d failed: %s\n", dest, port, strerror(errno));
        return 1;
    }

    uint8_t *frame = malloc(frame_size);
    uint8_t *datagram = malloc((size_t)VID1_HEADER_LEN + (size_t)mtu);
    if (!frame || !datagram) {
        fprintf(stderr, "out of memory\n");
        free(frame);
        free(datagram);
        close(sock);
        return 1;
    }

    struct timespec rst;
    clock_gettime(CLOCK_REALTIME, &rst);
    srand((unsigned)(rst.tv_sec ^ rst.tv_nsec ^ (long)getpid()));
    signal(SIGINT, request_stop);
    signal(SIGTERM, request_stop);

    printf("vidtx sending %ldx%ld RGB24 to %s:%d: %.3f fps, %u fragments/frame, mtu %ld\n",
           width, height, dest, port, fps, (unsigned)frag_count, mtu);
    fflush(stdout);

    double t_start = now_monotonic();
    double next_tx = 0.0;
    uint64_t frames_sent = 0;
    uint64_t fragments_sent = 0;
    uint64_t fragments_dropped = 0;
    uint64_t fragments_corrupted = 0;
    uint64_t payload_bytes_sent = 0;
    uint64_t wire_bytes_sent = 0;
    double first_capture = 0.0;
    double last_capture = 0.0;
    int rc = 0;

    for (uint64_t frame_index = 0;
         !stop_requested && (frame_limit == 0 || frame_index < frame_limit);
         frame_index++) {
        double frame_deadline = t_start + (double)frame_index / fps;
        sleep_until(frame_deadline);
        if (stop_requested)
            break;

        uint32_t frame_id = (uint32_t)frame_index;
        double capture_mono = now_monotonic();
        uint64_t timestamp_us = now_realtime_us();
        if (frames_sent == 0)
            first_capture = capture_mono;
        last_capture = capture_mono;
        generate_pattern(frame, (int)width, (int)height, frame_id, seed);

        for (uint16_t frag_id = 0; frag_id < frag_count; frag_id++) {
            size_t offset = (size_t)frag_id * (size_t)mtu;
            size_t len = frame_size - offset;
            if (len > (size_t)mtu)
                len = (size_t)mtu;

            memcpy(datagram, "VID1", 4);
            put_u32be(datagram + 4, frame_id);
            put_u16be(datagram + 8, frag_id);
            put_u16be(datagram + 10, frag_count);
            put_u64be(datagram + 12, timestamp_us);
            put_u16be(datagram + 20, (uint16_t)len);
            put_u32be(datagram + 22, crc32_compute(frame + offset, len));
            memcpy(datagram + VID1_HEADER_LEN, frame + offset, len);

            if (random_pct() < loss_pct) {
                fragments_dropped++;
                continue;
            }

            if (random_pct() < corrupt_pct && len > 0) {
                size_t pos = (size_t)rand() % len;
                datagram[VID1_HEADER_LEN + pos] ^= (uint8_t)(1u << (rand() & 7));
                fragments_corrupted++;
            }

            if (rate_kbps > 0.0) {
                double now = now_monotonic();
                if (next_tx > now) {
                    sleep_until(next_tx);
                    now = now_monotonic();
                }
                size_t dgram_len = (size_t)VID1_HEADER_LEN + len;
                next_tx = now + (double)dgram_len * 8.0 / (rate_kbps * 1000.0);
            }

            size_t dgram_len = (size_t)VID1_HEADER_LEN + len;
            ssize_t n = send(sock, datagram, dgram_len, 0);
            if (n < 0 || (size_t)n != dgram_len) {
                fprintf(stderr, "send fragment: %s\n", n < 0 ? strerror(errno) : "short datagram");
                rc = 1;
                stop_requested = 1;
                break;
            }
            fragments_sent++;
            payload_bytes_sent += len;
            wire_bytes_sent += dgram_len;
        }
        frames_sent++;
        if (rc != 0)
            break;
    }

    if (rc == 0) {
        uint8_t eof[VID1_HEADER_LEN];
        memcpy(eof, "VID1", 4);
        put_u32be(eof + 4, (uint32_t)frames_sent);
        put_u16be(eof + 8, 0);
        put_u16be(eof + 10, 0);
        put_u64be(eof + 12, now_realtime_us());
        put_u16be(eof + 20, 0);
        put_u32be(eof + 22, crc32_compute(NULL, 0));
        if (send(sock, eof, sizeof(eof), 0) != (ssize_t)sizeof(eof)) {
            fprintf(stderr, "send end-of-stream: %s\n", strerror(errno));
            rc = 1;
        } else {
            wire_bytes_sent += sizeof(eof);
        }
    }

    double elapsed = now_monotonic() - t_start;
    double capture_span = last_capture - first_capture;
    double avg_fps;
    if (frames_sent > 1 && capture_span > 0.0)
        avg_fps = (double)(frames_sent - 1) / capture_span;
    else
        avg_fps = elapsed > 0.0 ? (double)frames_sent / elapsed : 0.0;
    double avg_mbps = elapsed > 0.0 ? (double)wire_bytes_sent * 8.0 / elapsed / 1e6 : 0.0;
    printf("summary: frames_sent=%llu fragments_sent=%llu fragments_dropped=%llu "
           "fragments_corrupted=%llu payload_bytes=%llu wire_bytes=%llu "
           "elapsed=%.3fs avg_fps=%.2f avg_mbps=%.2f\n",
           (unsigned long long)frames_sent,
           (unsigned long long)fragments_sent,
           (unsigned long long)fragments_dropped,
           (unsigned long long)fragments_corrupted,
           (unsigned long long)payload_bytes_sent,
           (unsigned long long)wire_bytes_sent,
           elapsed, avg_fps, avg_mbps);

    free(frame);
    free(datagram);
    close(sock);
    return rc;
}
