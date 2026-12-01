#ifndef CRC32_H
#define CRC32_H

#include <stddef.h>
#include <stdint.h>

/* zlib-compatible CRC-32 (reflected polynomial 0xEDB88320).
 *
 * crc32_update() uses the same chaining convention as zlib crc32(): pass 0
 * as the initial value, and pass the previous return value when continuing
 * with more data. crc32_compute() is the one-shot convenience wrapper.
 */
uint32_t crc32_update(uint32_t crc, const uint8_t *buf, size_t len);
uint32_t crc32_compute(const uint8_t *buf, size_t len);

#endif
