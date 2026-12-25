#ifndef DD_STEAM_CHUNK_H
#define DD_STEAM_CHUNK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Computes Steam's zero-seeded Adler-32 checksum used to validate depot chunks.
uint32_t dd_steam_adler32(const uint8_t *data, size_t len);

/// Decompresses an already-AES-decrypted Steam depot chunk ("VSZa" Zstd or "VZa" LZMA1).
/// Returns true and writes decoded bytes into `out_buf` (capacity `out_cap`, exact `out_written`).
bool dd_steam_decompress_chunk(
    const uint8_t *decrypted_data,
    size_t decrypted_len,
    uint32_t expected_size,
    uint8_t *out_buf,
    size_t out_cap,
    size_t *out_written,
    char *out_error,
    size_t error_cap
);

#ifdef __cplusplus
}
#endif

#endif
