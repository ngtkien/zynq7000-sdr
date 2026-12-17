/* Exercise the daemon with simulated MMIO. Inject a bank flip mid-copy. */
#define _GNU_SOURCE
#include <assert.h>
#include <string.h>
#include <stdint.h>

static int flip;
static void *copy_with_commit(void *dst, const void *src, size_t size);

#define memcpy copy_with_commit
#define main sa_daemon_main
#include "../../target/sa_daemon.c"
#undef main
#undef memcpy

static void *copy_with_commit(void *dst, const void *src, size_t size)
{
    memcpy(dst, src, size / 2);
    if (flip) {
        g_reg[SA_REG_SEQ / 4]++;
        g_reg[SA_REG_BANK / 4] ^= 1;
        memset(g_buf + SA_BUF_BASE, 0x55, size);
    }
    memcpy((char *)dst + size / 2, (const char *)src + size / 2, size / 2);
    return dst;
}

int main(void)
{
    static uint32_t mmio[SA_AXI_SIZE / 4];
    g_reg = mmio;
    g_buf = (unsigned char *)mmio;
    g_fs_dec = 960000;
    crc32_init();
    for (g_nfft = 4096; g_nfft <= 8192; g_nfft *= 2) {
        g_reg[SA_REG_STATUS / 4] = g_nfft == 4096 ? 0 : 8;
        g_reg[SA_REG_SEQ / 4] = UINT32_MAX;
        g_reg[SA_REG_BANK / 4] = 0;
        flip = 1;
        assert(send_frame(-1, NULL, 0, UINT32_MAX) == 0);
        flip = 0;
        assert(send_frame(-1, NULL, 0, 0) == 64u + (size_t)g_nfft * 2);
    }
    puts("PASS: snapshot rejection and retry across sequence wrap");
    return 0;
}
