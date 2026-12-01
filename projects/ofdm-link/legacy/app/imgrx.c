/* imgrx — TCP file receiver speaking the IMG1 protocol.
 *
 * Protocol (all integers big-endian):
 *   magic   4 bytes  "IMG1"
 *   namelen 2 bytes  filename length N (basename only, no dirs)
 *   name    N bytes  utf-8 filename
 *   size    8 bytes  payload byte count
 *   sha256  32 bytes digest of payload
 *   payload size bytes
 *
 * Usage: imgrx [--port 5000] [--outdir rx] [--once]
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <time.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <netinet/in.h>

#include "sha256.h"

#define CHUNK 65536
#define MAX_NAMELEN 4096

static double now_monotonic(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/* returns 1 on success, 0 on clean EOF before first byte, -1 on error/early EOF */
static int recv_exact(int fd, uint8_t *buf, size_t len)
{
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, buf + got, len - got, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0)
            return got == 0 ? 0 : -1;
        got += (size_t)n;
    }
    return 1;
}

static uint16_t get_u16be(const uint8_t *p)
{
    return (uint16_t)((p[0] << 8) | p[1]);
}

static uint64_t get_u64be(const uint8_t *p)
{
    uint64_t v = 0;
    for (int i = 0; i < 8; i++)
        v = (v << 8) | p[i];
    return v;
}

/* strip any directory prefix, return basename within the (nul-terminated) name */
static const char *base_name(const char *name)
{
    const char *slash = strrchr(name, '/');
    return slash ? slash + 1 : name;
}

/* handle one connection; returns 0 on clean session, non-zero on mismatch/error */
static int handle_client(int conn, const char *outdir)
{
    uint8_t *buf = malloc(CHUNK);
    int bad = 0;
    for (;;) {
        uint8_t magic[4];
        int r = recv_exact(conn, magic, 4);
        if (r == 0)
            break;  /* clean EOF at file boundary: normal session end */
        if (r < 0) {
            fprintf(stderr, "  session ended: peer closed early\n");
            bad = 1;
            break;
        }
        if (memcmp(magic, "IMG1", 4) != 0) {
            fprintf(stderr, "  session ended: bad magic\n");
            bad = 1;
            break;
        }
        uint8_t nl[2];
        if (recv_exact(conn, nl, 2) != 1) { fprintf(stderr, "  session ended: truncated namelen\n"); bad = 1; break; }
        uint16_t namelen = get_u16be(nl);
        if (namelen == 0 || namelen > MAX_NAMELEN) {
            fprintf(stderr, "  session ended: bad namelen %u\n", namelen);
            bad = 1;
            break;
        }
        char namebuf[MAX_NAMELEN + 1];
        if (recv_exact(conn, (uint8_t *)namebuf, namelen) != 1) { fprintf(stderr, "  session ended: truncated name\n"); bad = 1; break; }
        namebuf[namelen] = '\0';
        if (strlen(namebuf) != namelen) {
            fprintf(stderr, "  session ended: filename contains NUL\n");
            bad = 1;
            break;
        }
        const char *base = base_name(namebuf);
        if (base[0] == '\0' || strcmp(base, ".") == 0 || strcmp(base, "..") == 0) {
            fprintf(stderr, "  session ended: rejecting unsafe filename '%s'\n", namebuf);
            bad = 1;
            break;
        }
        uint8_t sz[8];
        if (recv_exact(conn, sz, 8) != 1) { fprintf(stderr, "  session ended: truncated size\n"); bad = 1; break; }
        uint64_t size = get_u64be(sz);
        uint8_t want_hash[32];
        if (recv_exact(conn, want_hash, 32) != 1) { fprintf(stderr, "  session ended: truncated hash\n"); bad = 1; break; }

        char outpath[4096];
        snprintf(outpath, sizeof(outpath), "%s/%s", outdir, base);
        FILE *f = fopen(outpath, "wb");
        if (!f) {
            fprintf(stderr, "  cannot open %s: %s\n", outpath, strerror(errno));
            bad = 1;
            break;
        }
        double t0 = now_monotonic();
        sha256_ctx ctx;
        sha256_init(&ctx);
        uint64_t got = 0;
        int truncated = 0;
        while (got < size) {
            size_t want = size - got < CHUNK ? (size_t)(size - got) : CHUNK;
            ssize_t n = recv(conn, buf, want, 0);
            if (n < 0) {
                if (errno == EINTR) continue;
                truncated = 1;
                break;
            }
            if (n == 0) {
                truncated = 1;
                break;
            }
            fwrite(buf, 1, (size_t)n, f);
            sha256_update(&ctx, buf, (size_t)n);
            got += (uint64_t)n;
        }
        fclose(f);
        if (truncated) {
            fprintf(stderr, "  session ended: payload truncated\n");
            bad = 1;
            break;
        }
        double dt = now_monotonic() - t0;
        uint8_t digest[32];
        sha256_final(&ctx, digest);
        int ok = memcmp(digest, want_hash, 32) == 0;
        if (!ok) bad = 1;
        double mbps = dt > 0 ? (double)size * 8 / dt / 1e6 : 0;
        printf("  %s: %llu bytes in %.2fs = %.2f Mbps  sha256 %s\n",
               base, (unsigned long long)size, dt, mbps, ok ? "OK" : "MISMATCH!");
        fflush(stdout);
    }
    free(buf);
    return bad;
}

int main(int argc, char **argv)
{
    int port = 5000;
    int once = 0;
    const char *outdir = "rx";
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
            port = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--outdir") == 0 && i + 1 < argc) {
            outdir = argv[++i];
        } else if (strcmp(argv[i], "--once") == 0) {
            once = 1;
        } else {
            fprintf(stderr, "usage: imgrx [--port 5000] [--outdir rx] [--once]\n");
            return 2;
        }
    }

    struct stat st;
    if (stat(outdir, &st) != 0) {
        if (mkdir(outdir, 0755) != 0) {
            fprintf(stderr, "cannot create outdir %s: %s\n", outdir, strerror(errno));
            return 1;
        }
    }

    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) {
        perror("socket");
        return 1;
    }
    int one = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);
    if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        perror("bind");
        return 1;
    }
    if (listen(srv, 1) != 0) {
        perror("listen");
        return 1;
    }
    printf("imgrx listening on :%d, writing to %s/\n", port, outdir);
    fflush(stdout);

    int rc = 0;
    for (;;) {
        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        int conn = accept(srv, (struct sockaddr *)&peer, &plen);
        if (conn < 0) {
            if (errno == EINTR) continue;
            perror("accept");
            return 1;
        }
        uint8_t *ip = (uint8_t *)&peer.sin_addr.s_addr;
        printf("connection from %u.%u.%u.%u\n", ip[0], ip[1], ip[2], ip[3]);
        fflush(stdout);
        int bad = handle_client(conn, outdir);
        close(conn);
        if (bad) rc = 1;
        if (once)
            return rc;
    }
}
