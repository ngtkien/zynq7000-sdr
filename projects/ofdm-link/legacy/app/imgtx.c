/* imgtx — TCP file sender speaking the IMG1 protocol (see imgrx.c).
 *
 * Usage: imgtx <dest-ip> [--port 5000] <file> [file2 ...]
 *
 * Two passes per file: pass 1 computes SHA-256 and exact byte count,
 * pass 2 sends header + streamed payload in 64 KiB chunks. Files are
 * never loaded into memory as a whole.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <limits.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>
#include <netdb.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>

#include "sha256.h"

#define CHUNK 65536

static double now_monotonic(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static int send_all(int fd, const uint8_t *buf, size_t len)
{
    while (len > 0) {
        ssize_t n = send(fd, buf, len, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        buf += n;
        len -= (size_t)n;
    }
    return 0;
}

static void put_u16be(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

static void put_u64be(uint8_t *p, uint64_t v)
{
    for (int i = 0; i < 8; i++)
        p[i] = (uint8_t)(v >> (56 - i*8));
}

static const char *base_name(const char *path)
{
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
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

static int stat_changed(const struct stat *a, const struct stat *b)
{
    return a->st_dev != b->st_dev ||
           a->st_ino != b->st_ino ||
           a->st_size != b->st_size ||
           a->st_mtim.tv_sec != b->st_mtim.tv_sec ||
           a->st_mtim.tv_nsec != b->st_mtim.tv_nsec;
}

static void usage(const char *prog)
{
    fprintf(stderr, "usage: %s <dest-ip> [--port 5000] <file> [file2 ...]\n", prog);
}

int main(int argc, char **argv)
{
    int port = 5000;
    const char *dest = NULL;
    const char **files = calloc((size_t)argc, sizeof(char *));
    if (!files) {
        fprintf(stderr, "out of memory\n");
        return 1;
    }
    int nfiles = 0;

    for (int i = 1; i < argc; i++) {
        long vlong;
        if (strcmp(argv[i], "--port") == 0) {
            if (++i >= argc || parse_long_arg(argv[i], 1, 65535, &vlong) != 0) {
                fprintf(stderr, "invalid or missing --port\n");
                usage(argv[0]);
                free(files);
                return 2;
            }
            port = (int)vlong;
        } else if (!dest) {
            dest = argv[i];
        } else {
            files[nfiles++] = argv[i];
        }
    }
    if (!dest || nfiles == 0) {
        usage(argv[0]);
        free(files);
        return 2;
    }

    signal(SIGPIPE, SIG_IGN);

    char portstr[16];
    snprintf(portstr, sizeof(portstr), "%d", port);
    struct addrinfo hints = {0}, *res = NULL;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    int err = getaddrinfo(dest, portstr, &hints, &res);
    if (err != 0) {
        fprintf(stderr, "getaddrinfo: %s\n", gai_strerror(err));
        free(files);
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
        free(files);
        return 1;
    }

    uint8_t *buf = malloc(CHUNK);
    if (!buf) {
        fprintf(stderr, "out of memory\n");
        close(sock);
        free(files);
        return 1;
    }

    double t_start = now_monotonic();
    uint64_t total = 0;
    int rc = 0;

    for (int fi = 0; fi < nfiles; fi++) {
        const char *path = files[fi];
        /* pass 1: hash + size + initial stat snapshot */
        FILE *f = fopen(path, "rb");
        if (!f) {
            fprintf(stderr, "%s: %s\n", path, strerror(errno));
            rc = 1;
            continue;
        }
        struct stat st1;
        if (fstat(fileno(f), &st1) != 0) {
            fprintf(stderr, "%s: fstat: %s\n", path, strerror(errno));
            fclose(f);
            rc = 1;
            continue;
        }
        sha256_ctx ctx;
        sha256_init(&ctx);
        uint64_t size = 0;
        size_t n;
        while ((n = fread(buf, 1, CHUNK, f)) > 0) {
            sha256_update(&ctx, buf, n);
            size += n;
        }
        if (ferror(f)) {
            fprintf(stderr, "%s: read error: %s\n", path, strerror(errno));
            fclose(f);
            rc = 1;
            continue;
        }
        fclose(f);
        uint8_t digest[32];
        sha256_final(&ctx, digest);

        const char *name = base_name(path);
        size_t namelen = strlen(name);
        if (namelen == 0 || namelen > 4096) {
            fprintf(stderr, "%s: bad basename length\n", path);
            rc = 1;
            continue;
        }

        /* pass 2: reopen and verify file identity/metadata before sending header */
        f = fopen(path, "rb");
        if (!f) {
            fprintf(stderr, "%s: reopen failed: %s\n", path, strerror(errno));
            rc = 1;
            break;
        }
        struct stat st2;
        if (fstat(fileno(f), &st2) != 0) {
            fprintf(stderr, "%s: fstat: %s\n", path, strerror(errno));
            fclose(f);
            rc = 1;
            break;
        }
        if (stat_changed(&st1, &st2) || (st2.st_size >= 0 && (uint64_t)st2.st_size != size)) {
            fprintf(stderr, "%s: input file changed between passes, aborting\n", path);
            fclose(f);
            rc = 1;
            break;
        }

        size_t hdrlen = 4 + 2 + namelen + 8 + 32;
        uint8_t *hdr = malloc(hdrlen);
        if (!hdr) {
            fprintf(stderr, "out of memory\n");
            fclose(f);
            rc = 1;
            break;
        }
        memcpy(hdr, "IMG1", 4);
        put_u16be(hdr + 4, (uint16_t)namelen);
        memcpy(hdr + 6, name, namelen);
        put_u64be(hdr + 6 + namelen, size);
        memcpy(hdr + 6 + namelen + 8, digest, 32);
        if (send_all(sock, hdr, hdrlen) < 0) {
            fprintf(stderr, "send header: %s\n", strerror(errno));
            free(hdr);
            fclose(f);
            rc = 1;
            break;
        }
        free(hdr);

        sha256_ctx ctx2;
        sha256_init(&ctx2);
        uint64_t sent = 0;
        int sendfail = 0;
        while ((n = fread(buf, 1, CHUNK, f)) > 0) {
            if (sent + (uint64_t)n > size) {
                fprintf(stderr, "%s: input file changed (grew) during send, aborting\n", path);
                sendfail = 1;
                break;
            }
            sha256_update(&ctx2, buf, n);
            sent += (uint64_t)n;
            if (send_all(sock, buf, n) < 0) {
                fprintf(stderr, "send payload: %s\n", strerror(errno));
                sendfail = 1;
                break;
            }
        }
        if (!sendfail && ferror(f)) {
            fprintf(stderr, "%s: read error: %s\n", path, strerror(errno));
            sendfail = 1;
        }
        if (!sendfail) {
            struct stat st2_end;
            if (fstat(fileno(f), &st2_end) != 0 || stat_changed(&st1, &st2_end)) {
                fprintf(stderr, "%s: input file changed during send, aborting\n", path);
                sendfail = 1;
            } else if (sent != size) {
                fprintf(stderr, "%s: input file changed (size mismatch) between passes, aborting\n", path);
                sendfail = 1;
            } else {
                uint8_t digest2[32];
                sha256_final(&ctx2, digest2);
                if (memcmp(digest2, digest, 32) != 0) {
                    fprintf(stderr, "%s: input file hash changed between passes, aborting\n", path);
                    sendfail = 1;
                }
            }
        }
        fclose(f);
        if (sendfail) {
            rc = 1;
            break;
        }
        total += size;
        printf("sent %s: %llu bytes\n", path, (unsigned long long)size);
        fflush(stdout);
    }

    close(sock);
    double dt = now_monotonic() - t_start;
    if (dt > 0)
        printf("total %llu bytes in %.2fs = %.2f Mbps (including connect)\n",
               (unsigned long long)total, dt, (double)total * 8 / dt / 1e6);
    free(buf);
    free(files);
    return rc;
}
