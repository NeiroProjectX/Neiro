#ifndef NEIRO_7Z_AES_H
#define NEIRO_7Z_AES_H

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef __APPLE__
#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonDigest.h>
#endif

#define NEIRO_7Z_AES_MAX_CYCLES_POWER 24

typedef struct Neiro7zAesContext {
#ifdef __APPLE__
    CCCryptorRef cryptor;
#else
    uint32_t round_keys[60];
    uint8_t iv[16];
#endif
    int active;
} Neiro7zAesContext;

static inline void neiro_7z_secure_zero(void *ptr, size_t len) {
    if (!ptr || len == 0) return;
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len--) {
        *p++ = 0;
    }
}

#ifndef __APPLE__
/* Portable FIPS 180-4 SHA-256 and FIPS 197 AES-256-CBC for non-Apple test hosts. */

typedef struct NeiroSha256Ctx {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t data[64];
    size_t datalen;
} NeiroSha256Ctx;

static inline uint32_t neiro_rotr32(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32 - n));
}

static inline void neiro_sha256_transform(NeiroSha256Ctx *ctx, const uint8_t block[64]) {
    static const uint32_t k[64] = {
        0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u,
        0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
        0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
        0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
        0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
        0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
        0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u,
        0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
        0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
        0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
        0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u,
        0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
        0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u,
        0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
        0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
        0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
    };
    uint32_t w[64];
    for (int i = 0; i < 16; ++i) {
        w[i] = ((uint32_t)block[i * 4] << 24) |
               ((uint32_t)block[i * 4 + 1] << 16) |
               ((uint32_t)block[i * 4 + 2] << 8) |
               ((uint32_t)block[i * 4 + 3]);
    }
    for (int i = 16; i < 64; ++i) {
        uint32_t s0 = neiro_rotr32(w[i - 15], 7) ^ neiro_rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = neiro_rotr32(w[i - 2], 17) ^ neiro_rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = ctx->state[0], b = ctx->state[1], c = ctx->state[2], d = ctx->state[3];
    uint32_t e = ctx->state[4], f = ctx->state[5], g = ctx->state[6], h = ctx->state[7];
    for (int i = 0; i < 64; ++i) {
        uint32_t S1 = neiro_rotr32(e, 6) ^ neiro_rotr32(e, 11) ^ neiro_rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + S1 + ch + k[i] + w[i];
        uint32_t S0 = neiro_rotr32(a, 2) ^ neiro_rotr32(a, 13) ^ neiro_rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = S0 + maj;
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static inline void neiro_sha256_init(NeiroSha256Ctx *ctx) {
    ctx->datalen = 0;
    ctx->bitlen = 0;
    ctx->state[0] = 0x6a09e667u; ctx->state[1] = 0xbb67ae85u;
    ctx->state[2] = 0x3c6ef372u; ctx->state[3] = 0xa54ff53au;
    ctx->state[4] = 0x510e527fu; ctx->state[5] = 0x9b05688cu;
    ctx->state[6] = 0x1f83d9abu; ctx->state[7] = 0x5be0cd19u;
}

static inline void neiro_sha256_update(NeiroSha256Ctx *ctx, const uint8_t *in, size_t len) {
    for (size_t i = 0; i < len; ++i) {
        ctx->data[ctx->datalen++] = in[i];
        if (ctx->datalen == 64) {
            neiro_sha256_transform(ctx, ctx->data);
            ctx->bitlen += 512;
            ctx->datalen = 0;
        }
    }
}

static inline void neiro_sha256_final(NeiroSha256Ctx *ctx, uint8_t out[32]) {
    size_t i = ctx->datalen;
    ctx->bitlen += (uint64_t)ctx->datalen * 8;
    ctx->data[i++] = 0x80;
    if (i > 56) {
        while (i < 64) ctx->data[i++] = 0;
        neiro_sha256_transform(ctx, ctx->data);
        i = 0;
    }
    while (i < 56) ctx->data[i++] = 0;
    for (int shift = 56, idx = 56; shift >= 0; shift -= 8, ++idx) {
        ctx->data[idx] = (uint8_t)((ctx->bitlen >> shift) & 0xffu);
    }
    neiro_sha256_transform(ctx, ctx->data);
    for (int j = 0; j < 8; ++j) {
        out[j * 4]     = (uint8_t)((ctx->state[j] >> 24) & 0xffu);
        out[j * 4 + 1] = (uint8_t)((ctx->state[j] >> 16) & 0xffu);
        out[j * 4 + 2] = (uint8_t)((ctx->state[j] >> 8) & 0xffu);
        out[j * 4 + 3] = (uint8_t)(ctx->state[j] & 0xffu);
    }
}

static inline uint8_t neiro_aes_xtime(uint8_t x) {
    return (uint8_t)((x << 1) ^ ((x & 0x80u) ? 0x1bu : 0x00u));
}

static inline uint8_t neiro_aes_mul(uint8_t x, uint8_t y) {
    uint8_t res = 0;
    for (int i = 0; i < 8; ++i) {
        if (y & 1u) res ^= x;
        x = neiro_aes_xtime(x);
        y >>= 1;
    }
    return res;
}

static inline void neiro_aes256_expand_key(const uint8_t key[32], uint32_t rk[60]) {
    static const uint8_t sbox[256] = {
        0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
        0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
        0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
        0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
        0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
        0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
        0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
        0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
        0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
        0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
        0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
        0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
        0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
        0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
        0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
        0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16
    };
    static const uint32_t rcon[8] = {
        0x01000000u, 0x02000000u, 0x04000000u, 0x08000000u,
        0x10000000u, 0x20000000u, 0x40000000u, 0x80000000u
    };
    for (int i = 0; i < 8; ++i) {
        rk[i] = ((uint32_t)key[4 * i] << 24) |
                ((uint32_t)key[4 * i + 1] << 16) |
                ((uint32_t)key[4 * i + 2] << 8) |
                ((uint32_t)key[4 * i + 3]);
    }
    for (int i = 8; i < 60; ++i) {
        uint32_t temp = rk[i - 1];
        if (i % 8 == 0) {
            temp = ((uint32_t)sbox[(temp >> 16) & 0xffu] << 24) |
                   ((uint32_t)sbox[(temp >> 8) & 0xffu] << 16) |
                   ((uint32_t)sbox[temp & 0xffu] << 8) |
                   ((uint32_t)sbox[(temp >> 24) & 0xffu]);
            temp ^= rcon[(i / 8) - 1];
        } else if (i % 8 == 4) {
            temp = ((uint32_t)sbox[(temp >> 24) & 0xffu] << 24) |
                   ((uint32_t)sbox[(temp >> 16) & 0xffu] << 16) |
                   ((uint32_t)sbox[(temp >> 8) & 0xffu] << 8) |
                   ((uint32_t)sbox[temp & 0xffu]);
        }
        rk[i] = rk[i - 8] ^ temp;
    }
}

static inline void neiro_aes256_decrypt_block(const uint32_t rk[60], const uint8_t in[16], uint8_t out[16]) {
    static const uint8_t inv_sbox[256] = {
        0x52,0x09,0x6a,0xd5,0x30,0x36,0xa5,0x38,0xbf,0x40,0xa3,0x9e,0x81,0xf3,0xd7,0xfb,
        0x7c,0xe3,0x39,0x82,0x9b,0x2f,0xff,0x87,0x34,0x8e,0x43,0x44,0xc4,0xde,0xe9,0xcb,
        0x54,0x7b,0x94,0x32,0xa6,0xc2,0x23,0x3d,0xee,0x4c,0x95,0x0b,0x42,0xfa,0xc3,0x4e,
        0x08,0x2e,0xa1,0x66,0x28,0xd9,0x24,0xb2,0x76,0x5b,0xa2,0x49,0x6d,0x8b,0xd1,0x25,
        0x72,0xf8,0xf6,0x64,0x86,0x68,0x98,0x16,0xd4,0xa4,0x5c,0xcc,0x5d,0x65,0xb6,0x92,
        0x6c,0x70,0x48,0x50,0xfd,0xed,0xb9,0xda,0x5e,0x15,0x46,0x57,0xa7,0x8d,0x9d,0x84,
        0x90,0xd8,0xab,0x00,0x8c,0xbc,0xd3,0x0a,0xf7,0xe4,0x58,0x05,0xb8,0xb3,0x45,0x06,
        0xd0,0x2c,0x1e,0x8f,0xca,0x3f,0x0f,0x02,0xc1,0xaf,0xbd,0x03,0x01,0x13,0x8a,0x6b,
        0x3a,0x91,0x11,0x41,0x4f,0x67,0xdc,0xea,0x97,0xf2,0xcf,0xce,0xf0,0xb4,0xe6,0x73,
        0x96,0xac,0x74,0x22,0xe7,0xad,0x35,0x85,0xe2,0xf9,0x37,0xe8,0x1c,0x75,0xdf,0x6e,
        0x47,0xf1,0x1a,0x71,0x1d,0x29,0xc5,0x89,0x6f,0xb7,0x62,0x0e,0xaa,0x18,0xbe,0x1b,
        0xfc,0x56,0x3e,0x4b,0xc6,0xd2,0x79,0x20,0x9a,0xdb,0xc0,0xfe,0x78,0xcd,0x5a,0xf4,
        0x1f,0xdd,0xa8,0x33,0x88,0x07,0xc7,0x31,0xb1,0x12,0x10,0x59,0x27,0x80,0xec,0x5f,
        0x60,0x51,0x7f,0xa9,0x19,0xb5,0x4a,0x0d,0x2d,0xe5,0x7a,0x9f,0x93,0xc9,0x9c,0xef,
        0xa0,0xe0,0x3b,0x4d,0xae,0x2a,0xf5,0xb0,0xc8,0xeb,0xbb,0x3c,0x83,0x53,0x99,0x61,
        0x17,0x2b,0x04,0x7e,0xba,0x77,0xd6,0x26,0xe1,0x69,0x14,0x63,0x55,0x21,0x0c,0x7d
    };
    uint8_t s[16];
    memcpy(s, in, 16);
    for (int col = 0; col < 4; ++col) {
        uint32_t w = rk[56 + col];
        s[4 * col]     ^= (uint8_t)((w >> 24) & 0xffu);
        s[4 * col + 1] ^= (uint8_t)((w >> 16) & 0xffu);
        s[4 * col + 2] ^= (uint8_t)((w >> 8) & 0xffu);
        s[4 * col + 3] ^= (uint8_t)(w & 0xffu);
    }
    for (int round = 13; round >= 0; --round) {
        uint8_t t;
        /* InvShiftRows */
        t = s[13]; s[13] = s[9];  s[9]  = s[5];  s[5]  = s[1];  s[1]  = t;
        t = s[2];  s[2]  = s[10]; s[10] = t;
        t = s[6];  s[6]  = s[14]; s[14] = t;
        t = s[3];  s[3]  = s[7];  s[7]  = s[11]; s[11] = s[15]; s[15] = t;
        /* InvSubBytes */
        for (int i = 0; i < 16; ++i) s[i] = inv_sbox[s[i]];
        /* AddRoundKey */
        for (int col = 0; col < 4; ++col) {
            uint32_t w = rk[round * 4 + col];
            s[4 * col]     ^= (uint8_t)((w >> 24) & 0xffu);
            s[4 * col + 1] ^= (uint8_t)((w >> 16) & 0xffu);
            s[4 * col + 2] ^= (uint8_t)((w >> 8) & 0xffu);
            s[4 * col + 3] ^= (uint8_t)(w & 0xffu);
        }
        /* InvMixColumns */
        if (round > 0) {
            for (int col = 0; col < 4; ++col) {
                uint8_t a0 = s[4 * col], a1 = s[4 * col + 1], a2 = s[4 * col + 2], a3 = s[4 * col + 3];
                s[4 * col]     = neiro_aes_mul(a0, 14) ^ neiro_aes_mul(a1, 11) ^ neiro_aes_mul(a2, 13) ^ neiro_aes_mul(a3, 9);
                s[4 * col + 1] = neiro_aes_mul(a0, 9)  ^ neiro_aes_mul(a1, 14) ^ neiro_aes_mul(a2, 11) ^ neiro_aes_mul(a3, 13);
                s[4 * col + 2] = neiro_aes_mul(a0, 13) ^ neiro_aes_mul(a1, 9)  ^ neiro_aes_mul(a2, 14) ^ neiro_aes_mul(a3, 11);
                s[4 * col + 3] = neiro_aes_mul(a0, 11) ^ neiro_aes_mul(a1, 13) ^ neiro_aes_mul(a2, 9)  ^ neiro_aes_mul(a3, 14);
            }
        }
    }
    memcpy(out, s, 16);
}
#endif

static inline int neiro_7z_aes_parse_properties(
    const uint8_t *props,
    size_t props_size,
    uint8_t *num_cycles_power_out,
    uint8_t salt_out[16],
    size_t *salt_size_out,
    uint8_t iv_out[16]
) {
    memset(salt_out, 0, 16);
    memset(iv_out, 0, 16);
    if (props_size == 0) {
        *num_cycles_power_out = 0;
        *salt_size_out = 0;
        return 0;
    }
    if (!props) return -1;
    uint8_t b0 = props[0];
    uint8_t cycles = b0 & 0x3fu;
    *num_cycles_power_out = cycles;
    if ((b0 & 0xc0u) == 0) {
        *salt_size_out = 0;
        return 0;
    }
    if (props_size < 2) return -1;
    uint8_t b1 = props[1];
    size_t salt_size = ((size_t)((b0 >> 7) & 1u) + (size_t)(b1 >> 4));
    size_t iv_size = ((size_t)((b0 >> 6) & 1u) + (size_t)(b1 & 0x0fu));
    if (salt_size > 16 || iv_size > 16 || 2 + salt_size + iv_size > props_size) {
        return -1;
    }
    if (salt_size > 0) memcpy(salt_out, props + 2, salt_size);
    if (iv_size > 0) memcpy(iv_out, props + 2 + salt_size, iv_size);
    *salt_size_out = salt_size;
    return 0;
}

static inline int neiro_7z_utf8_to_utf16le(const char *utf8, uint8_t **out_bytes, size_t *out_len) {
    size_t slen = strlen(utf8);
    if (slen > 16384) return -1;
    uint8_t *buf = (uint8_t *)malloc(slen * 4 + 4);
    if (!buf) return -1;
    size_t pos = 0;
    const unsigned char *s = (const unsigned char *)utf8;
    for (size_t i = 0; i < slen;) {
        uint32_t cp = s[i];
        if (cp < 0x80u) {
            ++i;
        } else if ((cp & 0xe0u) == 0xc0u && i + 1 < slen && (s[i + 1] & 0xc0u) == 0x80u) {
            cp = ((cp & 0x1fu) << 6) | (uint32_t)(s[i + 1] & 0x3fu);
            i += 2;
        } else if ((cp & 0xf0u) == 0xe0u && i + 2 < slen &&
                   (s[i + 1] & 0xc0u) == 0x80u && (s[i + 2] & 0xc0u) == 0x80u) {
            cp = ((cp & 0x0fu) << 12) | ((uint32_t)(s[i + 1] & 0x3fu) << 6) | (uint32_t)(s[i + 2] & 0x3fu);
            i += 3;
        } else if ((cp & 0xf8u) == 0xf0u && i + 3 < slen &&
                   (s[i + 1] & 0xc0u) == 0x80u && (s[i + 2] & 0xc0u) == 0x80u && (s[i + 3] & 0xc0u) == 0x80u) {
            cp = ((cp & 0x07u) << 18) | ((uint32_t)(s[i + 1] & 0x3fu) << 12) |
                 ((uint32_t)(s[i + 2] & 0x3fu) << 6) | (uint32_t)(s[i + 3] & 0x3fu);
            i += 4;
        } else {
            ++i;
        }
        if (cp <= 0xffffu) {
            buf[pos++] = (uint8_t)(cp & 0xffu);
            buf[pos++] = (uint8_t)((cp >> 8) & 0xffu);
        } else if (cp <= 0x10ffffu) {
            cp -= 0x10000u;
            uint16_t hi = (uint16_t)(0xd800u | (cp >> 10));
            uint16_t lo = (uint16_t)(0xdc00u | (cp & 0x3ffu));
            buf[pos++] = (uint8_t)(hi & 0xffu);
            buf[pos++] = (uint8_t)((hi >> 8) & 0xffu);
            buf[pos++] = (uint8_t)(lo & 0xffu);
            buf[pos++] = (uint8_t)((lo >> 8) & 0xffu);
        }
    }
    *out_bytes = buf;
    *out_len = pos;
    return 0;
}

static inline int neiro_7z_aes_derive_key_ex(
    const char *passphrase_utf8,
    uint8_t num_cycles_power,
    const uint8_t *salt,
    size_t salt_size,
    uint8_t key_out[32],
    int (*should_stop)(void)
) {
    if (!passphrase_utf8 || salt_size > 16) return -1;
    uint8_t *pw16 = NULL;
    size_t pw16_len = 0;
    if (neiro_7z_utf8_to_utf16le(passphrase_utf8, &pw16, &pw16_len) != 0) return -1;

    if (num_cycles_power == 0x3fu) {
        memset(key_out, 0, 32);
        size_t pos = 0;
        if (salt_size > 0) {
            size_t n = salt_size < 32 ? salt_size : 32;
            memcpy(key_out, salt, n);
            pos += n;
        }
        if (pos < 32 && pw16_len > 0) {
            size_t n = pw16_len < (32 - pos) ? pw16_len : (32 - pos);
            memcpy(key_out + pos, pw16, n);
        }
        neiro_7z_secure_zero(pw16, pw16_len);
        free(pw16);
        return 0;
    }

    if (num_cycles_power > NEIRO_7Z_AES_MAX_CYCLES_POWER) {
        neiro_7z_secure_zero(pw16, pw16_len);
        free(pw16);
        return -1;
    }

    uint64_t num_rounds = ((uint64_t)1) << num_cycles_power;
    uint8_t counter[8];
    memset(counter, 0, sizeof(counter));

#ifdef __APPLE__
    CC_SHA256_CTX sha;
    CC_SHA256_Init(&sha);
    for (uint64_t r = 0; r < num_rounds; ++r) {
        if (should_stop && (r & 0x3ffu) == 0 && should_stop()) {
            neiro_7z_secure_zero(&sha, sizeof(sha));
            neiro_7z_secure_zero(pw16, pw16_len);
            free(pw16);
            return -1;
        }
        if (salt_size > 0) CC_SHA256_Update(&sha, salt, (CC_LONG)salt_size);
        if (pw16_len > 0) CC_SHA256_Update(&sha, pw16, (CC_LONG)pw16_len);
        CC_SHA256_Update(&sha, counter, 8);
        for (int b = 0; b < 8; ++b) {
            if (++counter[b] != 0) break;
        }
    }
    CC_SHA256_Final(key_out, &sha);
    neiro_7z_secure_zero(&sha, sizeof(sha));
#else
    NeiroSha256Ctx sha;
    neiro_sha256_init(&sha);
    for (uint64_t r = 0; r < num_rounds; ++r) {
        if (should_stop && (r & 0x3ffu) == 0 && should_stop()) {
            neiro_7z_secure_zero(&sha, sizeof(sha));
            neiro_7z_secure_zero(pw16, pw16_len);
            free(pw16);
            return -1;
        }
        if (salt_size > 0) neiro_sha256_update(&sha, salt, salt_size);
        if (pw16_len > 0) neiro_sha256_update(&sha, pw16, pw16_len);
        neiro_sha256_update(&sha, counter, 8);
        for (int b = 0; b < 8; ++b) {
            if (++counter[b] != 0) break;
        }
    }
    neiro_sha256_final(&sha, key_out);
    neiro_7z_secure_zero(&sha, sizeof(sha));
#endif

    neiro_7z_secure_zero(pw16, pw16_len);
    free(pw16);
    return 0;
}

static inline int neiro_7z_aes_derive_key(
    const char *passphrase_utf8,
    uint8_t num_cycles_power,
    const uint8_t *salt,
    size_t salt_size,
    uint8_t key_out[32]
) {
    return neiro_7z_aes_derive_key_ex(passphrase_utf8, num_cycles_power, salt, salt_size, key_out, NULL);
}

static inline void neiro_7z_aes_free(Neiro7zAesContext *ctx) {
    if (!ctx) return;
#ifdef __APPLE__
    if (ctx->cryptor) {
        CCCryptorRelease(ctx->cryptor);
        ctx->cryptor = NULL;
    }
#else
    neiro_7z_secure_zero(ctx->round_keys, sizeof(ctx->round_keys));
    neiro_7z_secure_zero(ctx->iv, sizeof(ctx->iv));
#endif
    ctx->active = 0;
}

static inline int neiro_7z_aes_init(Neiro7zAesContext *ctx, const uint8_t key[32], const uint8_t iv[16]) {
    if (!ctx) return -1;
    neiro_7z_aes_free(ctx);
#ifdef __APPLE__
    CCCryptorStatus st = CCCryptorCreateWithMode(
        kCCDecrypt,
        kCCModeCBC,
        kCCAlgorithmAES,
        ccNoPadding,
        iv,
        key,
        kCCKeySizeAES256,
        NULL,
        0,
        0,
        0,
        &ctx->cryptor
    );
    if (st != kCCSuccess || !ctx->cryptor) {
        ctx->cryptor = NULL;
        ctx->active = 0;
        return -1;
    }
#else
    neiro_aes256_expand_key(key, ctx->round_keys);
    memcpy(ctx->iv, iv, 16);
#endif
    ctx->active = 1;
    return 0;
}

static inline int neiro_7z_aes_decrypt(
    Neiro7zAesContext *ctx,
    const uint8_t *in_buf,
    uint8_t *out_buf,
    size_t len
) {
    if (!ctx || !ctx->active || (len & 15u) != 0) return -1;
    if (len == 0) return 0;
#ifdef __APPLE__
    size_t moved = 0;
    CCCryptorStatus st = CCCryptorUpdate(ctx->cryptor, in_buf, len, out_buf, len, &moved);
    if (st != kCCSuccess || moved != len) return -1;
    return 0;
#else
    for (size_t off = 0; off < len; off += 16) {
        uint8_t cipher_copy[16];
        uint8_t plain_block[16];
        memcpy(cipher_copy, in_buf + off, 16);
        neiro_aes256_decrypt_block(ctx->round_keys, cipher_copy, plain_block);
        for (int i = 0; i < 16; ++i) {
            out_buf[off + (size_t)i] = plain_block[i] ^ ctx->iv[i];
        }
        memcpy(ctx->iv, cipher_copy, 16);
    }
    return 0;
#endif
}

#endif /* NEIRO_7Z_AES_H */
