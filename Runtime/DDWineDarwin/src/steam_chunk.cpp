#include "dd_steam_chunk.h"

#include <TargetConditionals.h>
#include <cstdio>
#include <cstring>

#if defined(__has_include)
#if __has_include(<zstd.h>) && __has_include(<lzma.h>)
#define DD_HAS_ZSTD_LZMA 1
#include <lzma.h>
#include <zstd.h>
#endif
#endif

uint32_t dd_steam_adler32(const uint8_t *data, size_t len) {
    if (!data || len == 0) return 0;
    uint32_t a = 0;
    uint32_t b = 0;
    const uint32_t mod = 65521;
    size_t i = 0;
    while (i < len) {
        size_t block = len - i;
        if (block > 5552) block = 5552;
        for (size_t j = 0; j < block; ++j) {
            a += data[i + j];
            b += a;
        }
        a %= mod;
        b %= mod;
        i += block;
    }
    return a | (b << 16);
}

bool dd_steam_decompress_chunk(
    const uint8_t *decrypted_data,
    size_t decrypted_len,
    uint32_t expected_size,
    uint8_t *out_buf,
    size_t out_cap,
    size_t *out_written,
    char *out_error,
    size_t error_cap
) {
    if (!decrypted_data || !out_buf || out_cap < expected_size) {
        if (out_error && error_cap) std::snprintf(out_error, error_cap, "Invalid output buffer");
        return false;
    }

#ifdef DD_HAS_ZSTD_LZMA
    // Steam "VSZa" Zstandard chunk: 8-byte header + Zstd frame + optional trailing footer.
    // Use ZSTD_decompressStream so trailing footer bytes after the Zstd frame end do not
    // trigger ZSTD_error_srcSize_wrong ("Src size is incorrect").
    if (decrypted_len > 8 && std::memcmp(decrypted_data, "VSZa", 4) == 0) {
        ZSTD_DStream *dstream = ZSTD_createDStream();
        if (!dstream) {
            if (out_error && error_cap) std::snprintf(out_error, error_cap, "ZSTD_createDStream failed");
            return false;
        }
        ZSTD_initDStream(dstream);
        ZSTD_inBuffer in_buf{decrypted_data + 8, decrypted_len - 8, 0};
        ZSTD_outBuffer out_z{out_buf, out_cap, 0};
        size_t res = 1;
        while (in_buf.pos < in_buf.size && out_z.pos < out_z.size) {
            res = ZSTD_decompressStream(dstream, &out_z, &in_buf);
            if (ZSTD_isError(res)) {
                ZSTD_freeDStream(dstream);
                if (out_error && error_cap) {
                    std::snprintf(out_error, error_cap, "ZSTD_decompressStream failed: %s", ZSTD_getErrorName(res));
                }
                return false;
            }
            if (res == 0) {
                break;  // Zstd frame complete; ignore trailing Steam footer bytes.
            }
        }
        ZSTD_freeDStream(dstream);
        if (out_written) *out_written = out_z.pos;
        if (out_z.pos != expected_size) {
            if (out_error && error_cap) {
                std::snprintf(out_error, error_cap, "VSZa size mismatch (%zu != %u)", out_z.pos, expected_size);
            }
            return false;
        }
        return true;
    }

    // Steam "VZa" VZip LZMA1 chunk: 7-byte header + 5-byte props + raw LZMA1 + 10-byte footer ("...zv").
    if (decrypted_len > 22 && std::memcmp(decrypted_data, "VZa", 3) == 0 &&
        decrypted_data[decrypted_len - 2] == 'z' && decrypted_data[decrypted_len - 1] == 'v') {
        const uint8_t *props = decrypted_data + 7;
        const uint8_t *comp = decrypted_data + 12;
        const size_t comp_len = decrypted_len - 22;

        // Build standard 13-byte LZMA-Alone header (5-byte props + 8-byte LE uncompressed size).
        uint8_t alone_hdr[13];
        std::memcpy(alone_hdr, props, 5);
        uint64_t sz64 = expected_size;
        std::memcpy(alone_hdr + 5, &sz64, 8);

        lzma_stream strm = LZMA_STREAM_INIT;
        lzma_ret ret = lzma_alone_decoder(&strm, UINT64_MAX);
        if (ret != LZMA_OK) {
            if (out_error && error_cap) std::snprintf(out_error, error_cap, "lzma_alone_decoder init failed");
            return false;
        }

        strm.next_in = alone_hdr;
        strm.avail_in = sizeof(alone_hdr);
        strm.next_out = out_buf;
        strm.avail_out = out_cap;
        ret = lzma_code(&strm, LZMA_RUN);
        if (ret == LZMA_OK) {
            strm.next_in = comp;
            strm.avail_in = comp_len;
            ret = lzma_code(&strm, LZMA_FINISH);
        }
        const size_t total_out = strm.total_out;
        lzma_end(&strm);

        if (ret != LZMA_STREAM_END && total_out != expected_size) {
            if (out_error && error_cap) std::snprintf(out_error, error_cap, "LZMA decode failed (%d)", static_cast<int>(ret));
            return false;
        }
        if (out_written) *out_written = total_out;
        return total_out == expected_size;
    }
#endif

    // Uncompressed raw chunk fallback when Steam stores a chunk without VSZa/VZa/PK framing.
    if (decrypted_len == expected_size) {
        std::memcpy(out_buf, decrypted_data, expected_size);
        if (out_written) *out_written = expected_size;
        return true;
    }

    if (out_error && error_cap) {
        std::snprintf(out_error, error_cap, "Unsupported Steam chunk compression header");
    }
    return false;
}
