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
#include <time.h>
#include <unistd.h>
#include <netdb.h>
#include <sys/socket.h>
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

int main(int argc, char **argv)
{
    int port = 5000;
    const char *dest = NULL;
    const char **files = calloc((size_t)argc, sizeof(char *));
    int nfiles = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--port") == 0) {
            if (++i >= argc) {
                fprintf(stderr, "--port needs an argument\n");
                return 2;
            }
            port = atoi(argv[i]);
        } else if (!dest) {
            dest = argv[i];
        } else {
            files[nfiles++] = argv[i];
        }
    }
    if (!dest || nfiles == 0) {
        fprintf(stderr, "usage: imgtx <dest-ip> [--port 5000] <file> [file2 ...]\n");
        return 2;
    }

    char portstr[16];
    snprintf(portstr, sizeof(portstr), "%d", port);
    struct addrinfo hints = {0}, *res = NULL;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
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

    double t_start = now_monotonic();
    uint64_t total = 0;
    uint8_t *buf = malloc(CHUNK);
    int rc = 0;

    for (int fi = 0; fi < nfiles; fi++) {
        const char *path = files[fi];
        /* pass 1: hash + size */
        FILE *f = fopen(path, "rb");
        if (!f) {
            fprintf(stderr, "%s: %s\n", path, strerror(errno));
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
        fclose(f);

        const char *name = base_name(path);
        size_t namelen = strlen(name);
        if (namelen == 0 || namelen > 4096) {
            fprintf(stderr, "%s: bad basename length\n", path);
            rc = 1;
            continue;
        }

        /* pass 2: header + streamed payload */
        size_t hdrlen = 4 + 2 + namelen + 8 + 32;
        uint8_t *hdr = malloc(hdrlen);
        memcpy(hdr, "IMG1", 4);
        put_u16be(hdr + 4, (uint16_t)namelen);
        memcpy(hdr + 6, name, namelen);
        put_u64be(hdr + 6 + namelen, size);
        uint8_t digest[32];
        sha256_final(&ctx, digest);
        memcpy(hdr + 6 + namelen + 8, digest, 32);
        if (send_all(sock, hdr, hdrlen) < 0) {
            fprintf(stderr, "send header: %s\n", strerror(errno));
            free(hdr);
            rc = 1;
            break;
        }
        free(hdr);

        f = fopen(path, "rb");
        if (!f) {
            fprintf(stderr, "%s: reopen failed: %s\n", path, strerror(errno));
            rc = 1;
            break;
        }
        int sendfail = 0;
        while ((n = fread(buf, 1, CHUNK, f)) > 0) {
            if (send_all(sock, buf, n) < 0) {
                fprintf(stderr, "send payload: %s\n", strerror(errno));
                sendfail = 1;
                break;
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
