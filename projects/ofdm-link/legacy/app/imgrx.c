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
#include <limits.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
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

static int open_temp_file(const char *outdir, unsigned long *seq,
                          char *tmppath, size_t tmppath_sz, FILE **out_fp)
{
    for (int attempt = 0; attempt < 1024; attempt++) {
        int tlen = snprintf(tmppath, tmppath_sz, "%s/.imgrx.%ld.%lu.tmp",
                            outdir, (long)getpid(), (*seq)++);
        if (tlen < 0 || (size_t)tlen >= tmppath_sz) {
            errno = ENAMETOOLONG;
            return -1;
        }
        int fd = open(tmppath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0644);
        if (fd < 0) {
            if (errno == EEXIST)
                continue;
            return -1;
        }
        FILE *f = fdopen(fd, "wb");
        if (!f) {
            int saved = errno;
            close(fd);
            unlink(tmppath);
            errno = saved;
            return -1;
        }
        *out_fp = f;
        return 0;
    }
    errno = EEXIST;
    return -1;
}

/* handle one connection; returns 0 on clean session, non-zero on mismatch/error */
static int handle_client(int conn, const char *outdir)
{
    uint8_t *buf = malloc(CHUNK);
    if (!buf) {
        fprintf(stderr, "  out of memory\n");
        return 1;
    }
    unsigned long tmp_seq = 0;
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
        int plen = snprintf(outpath, sizeof(outpath), "%s/%s", outdir, base);
        if (plen < 0 || (size_t)plen >= sizeof(outpath)) {
            fprintf(stderr, "  session ended: output path too long\n");
            bad = 1;
            break;
        }
        struct stat existing_st;
        if (lstat(outpath, &existing_st) == 0) {
            fprintf(stderr, "  refusing to overwrite existing %s\n", outpath);
            bad = 1;
            break;
        }

        char tmppath[4096];
        FILE *f = NULL;
        if (open_temp_file(outdir, &tmp_seq, tmppath, sizeof(tmppath), &f) != 0) {
            fprintf(stderr, "  cannot open temp file for %s: %s\n", outpath, strerror(errno));
            bad = 1;
            break;
        }
        double t0 = now_monotonic();
        sha256_ctx ctx;
        sha256_init(&ctx);
        uint64_t got = 0;
        int truncated = 0;
        int write_err = 0;
        int write_errno = 0;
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
            size_t w = fwrite(buf, 1, (size_t)n, f);
            if (w > 0)
                sha256_update(&ctx, buf, w);
            if (w != (size_t)n) {
                write_err = 1;
                write_errno = errno;
                break;
            }
            got += (uint64_t)n;
        }
        if (!write_err && fflush(f) != 0) {
            write_err = 1;
            write_errno = errno;
        }
        if (fclose(f) != 0 && !write_err) {
            write_err = 1;
            write_errno = errno;
        }
        if (write_err) {
            unlink(tmppath);
            fprintf(stderr, "  write error on %s: %s\n", outpath, strerror(write_errno));
            bad = 1;
            break;
        }
        if (truncated) {
            unlink(tmppath);
            fprintf(stderr, "  session ended: payload truncated\n");
            bad = 1;
            break;
        }
        double dt = now_monotonic() - t0;
        uint8_t digest[32];
        sha256_final(&ctx, digest);
        int ok = memcmp(digest, want_hash, 32) == 0;
        double mbps = dt > 0 ? (double)size * 8 / dt / 1e6 : 0;
        if (!ok) {
            unlink(tmppath);
            bad = 1;
            printf("  %s: %llu bytes in %.2fs = %.2f Mbps  sha256 MISMATCH!\n",
                   base, (unsigned long long)size, dt, mbps);
            fflush(stdout);
            continue;
        }
        if (link(tmppath, outpath) != 0) {
            int link_errno = errno;
            unlink(tmppath);
            fprintf(stderr, "  cannot commit %s: %s\n", outpath, strerror(link_errno));
            bad = 1;
            break;
        }
        if (unlink(tmppath) != 0) {
            fprintf(stderr, "  warning: cannot remove temp file %s: %s\n",
                    tmppath, strerror(errno));
        }
        printf("  %s: %llu bytes in %.2fs = %.2f Mbps  sha256 OK\n",
               base, (unsigned long long)size, dt, mbps);
        fflush(stdout);
    }
    free(buf);
    return bad;
}

static void usage(const char *prog)
{
    fprintf(stderr, "usage: %s [--port 5000] [--outdir rx] [--once]\n", prog);
}

int main(int argc, char **argv)
{
    int port = 5000;
    int once = 0;
    const char *outdir = "rx";
    for (int i = 1; i < argc; i++) {
        long vlong;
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
        } else if (strcmp(argv[i], "--once") == 0) {
            once = 1;
        } else {
            usage(argv[0]);
            return 2;
        }
    }

    signal(SIGPIPE, SIG_IGN);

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
        close(srv);
        return 1;
    }
    if (listen(srv, 1) != 0) {
        perror("listen");
        close(srv);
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
            close(srv);
            return 1;
        }
        uint8_t *ip = (uint8_t *)&peer.sin_addr.s_addr;
        printf("connection from %u.%u.%u.%u\n", ip[0], ip[1], ip[2], ip[3]);
        fflush(stdout);
        int bad = handle_client(conn, outdir);
        close(conn);
        if (bad) rc = 1;
        if (once) {
            close(srv);
            return rc;
        }
    }
}
