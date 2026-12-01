/* Table-driven zlib-compatible CRC-32 (reflected polynomial 0xEDB88320). */
#include "crc32.h"

#define CRC32_POLY 0xedb88320u

static uint32_t crc32_table[256];
static int crc32_table_ready = 0;

static void crc32_init_table(void)
{
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int bit = 0; bit < 8; bit++)
            c = (c & 1u) ? (c >> 1) ^ CRC32_POLY : c >> 1;
        crc32_table[i] = c;
    }
    crc32_table_ready = 1;
}

uint32_t crc32_update(uint32_t crc, const uint8_t *buf, size_t len)
{
    if (!crc32_table_ready)
        crc32_init_table();

    uint32_t c = crc ^ 0xffffffffu;
    for (size_t i = 0; i < len; i++)
        c = crc32_table[(c ^ buf[i]) & 0xffu] ^ (c >> 8);
    return c ^ 0xffffffffu;
}

uint32_t crc32_compute(const uint8_t *buf, size_t len)
{
    return crc32_update(0, buf, len);
}
