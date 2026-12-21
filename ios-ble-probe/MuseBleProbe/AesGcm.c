#include "AesGcm.h"

#include <CommonCrypto/CommonCryptor.h>
#include <string.h>

static int aes256_ecb_encrypt_block(
    CCCryptorRef cryptor,
    const uint8_t in_block[16],
    uint8_t out_block[16]
) {
    size_t moved = 0;
    CCCryptorStatus st = CCCryptorUpdate(cryptor, in_block, 16, out_block, 16, &moved);
    return (st == kCCSuccess && moved == 16) ? 0 : -1;
}

static void xor_block(uint8_t dst[16], const uint8_t src[16]) {
    for (size_t i = 0; i < 16; i++) {
        dst[i] ^= src[i];
    }
}

static void inc32(uint8_t counter[16]) {
    uint32_t v = ((uint32_t)counter[12] << 24) |
                 ((uint32_t)counter[13] << 16) |
                 ((uint32_t)counter[14] << 8) |
                 ((uint32_t)counter[15]);
    v += 1U;
    counter[12] = (uint8_t)(v >> 24);
    counter[13] = (uint8_t)(v >> 16);
    counter[14] = (uint8_t)(v >> 8);
    counter[15] = (uint8_t)(v);
}

static void put_be64(uint8_t out[8], uint64_t val) {
    for (int i = 0; i < 8; i++) {
        out[i] = (uint8_t)(val >> (56 - i * 8));
    }
}

/* GF(2^128) multiplication per NIST SP 800-38D Algorithm 1 (R = 0xE1 || 0^120). */
static void gf128_mul(uint8_t out[16], const uint8_t x[16], const uint8_t y[16]) {
    uint8_t z[16];
    uint8_t v[16];
    memset(z, 0, sizeof(z));
    memcpy(v, y, sizeof(v));

    for (int i = 0; i < 16; i++) {
        uint8_t xi = x[i];
        for (int bit = 7; bit >= 0; bit--) {
            if ((xi >> bit) & 1U) {
                xor_block(z, v);
            }
            uint8_t lsb = v[15] & 1U;
            for (int j = 15; j > 0; j--) {
                v[j] = (uint8_t)((v[j] >> 1) | ((v[j - 1] & 1U) << 7));
            }
            v[0] = (uint8_t)(v[0] >> 1);
            if (lsb) {
                v[0] ^= 0xE1U;
            }
        }
    }
    memcpy(out, z, sizeof(z));
}

static void ghash_update(
    uint8_t acc[16],
    const uint8_t h[16],
    const uint8_t *data,
    size_t len
) {
    size_t offset = 0;
    while (offset < len) {
        uint8_t block[16];
        memset(block, 0, sizeof(block));
        size_t take = len - offset;
        if (take > 16) {
            take = 16;
        }
        memcpy(block, data + offset, take);
        xor_block(acc, block);
        gf128_mul(acc, acc, h);
        offset += take;
    }
}

static void compute_tag(
    CCCryptorRef cryptor,
    const uint8_t h[16],
    const uint8_t j0[16],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *ciphertext,
    size_t ciphertext_len,
    uint8_t tag[16]
) {
    uint8_t acc[16];
    memset(acc, 0, sizeof(acc));

    if (aad != NULL && aad_len > 0) {
        ghash_update(acc, h, aad, aad_len);
    }
    if (ciphertext != NULL && ciphertext_len > 0) {
        ghash_update(acc, h, ciphertext, ciphertext_len);
    }

    uint8_t lens[16];
    put_be64(lens, (uint64_t)aad_len * 8ULL);
    put_be64(lens + 8, (uint64_t)ciphertext_len * 8ULL);
    ghash_update(acc, h, lens, sizeof(lens));

    uint8_t s0[16];
    aes256_ecb_encrypt_block(cryptor, j0, s0);
    for (int i = 0; i < 16; i++) {
        tag[i] = (uint8_t)(acc[i] ^ s0[i]);
    }
}

static int gctr(
    CCCryptorRef cryptor,
    const uint8_t icb[16],
    const uint8_t *input,
    size_t len,
    uint8_t *output
) {
    uint8_t counter[16];
    memcpy(counter, icb, sizeof(counter));

    size_t offset = 0;
    while (offset < len) {
        uint8_t ks[16];
        if (aes256_ecb_encrypt_block(cryptor, counter, ks) != 0) {
            return -1;
        }
        size_t take = len - offset;
        if (take > 16) {
            take = 16;
        }
        for (size_t i = 0; i < take; i++) {
            output[offset + i] = (uint8_t)(input[offset + i] ^ ks[i]);
        }
        inc32(counter);
        offset += take;
    }
    return 0;
}

static int create_aes256_ecb_cryptor(const uint8_t key[32], CCCryptorRef *out_ref) {
    CCCryptorStatus st = CCCryptorCreate(
        kCCEncrypt,
        kCCAlgorithmAES,
        kCCOptionECBMode,
        key,
        32,
        NULL,
        out_ref
    );
    return (st == kCCSuccess) ? 0 : -1;
}

int muse_aes256_gcm_encrypt(
    const uint8_t key[32],
    const uint8_t iv[12],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *plaintext,
    size_t plaintext_len,
    uint8_t *ciphertext,
    uint8_t tag[16]
) {
    if (key == NULL || iv == NULL || tag == NULL) {
        return -1;
    }
    if (plaintext_len > 0 && (plaintext == NULL || ciphertext == NULL)) {
        return -1;
    }
    if (aad_len > 0 && aad == NULL) {
        return -1;
    }

    CCCryptorRef cryptor = NULL;
    if (create_aes256_ecb_cryptor(key, &cryptor) != 0) {
        return -1;
    }

    uint8_t zero[16];
    uint8_t h[16];
    memset(zero, 0, sizeof(zero));
    int rc = aes256_ecb_encrypt_block(cryptor, zero, h);
    if (rc == 0) {
        uint8_t j0[16];
        memcpy(j0, iv, 12);
        j0[12] = 0;
        j0[13] = 0;
        j0[14] = 0;
        j0[15] = 1;

        uint8_t ctr[16];
        memcpy(ctr, j0, sizeof(ctr));
        inc32(ctr);

        if (plaintext_len > 0) {
            rc = gctr(cryptor, ctr, plaintext, plaintext_len, ciphertext);
        }
        if (rc == 0) {
            compute_tag(cryptor, h, j0, aad, aad_len, ciphertext, plaintext_len, tag);
        }
    }

    CCCryptorRelease(cryptor);
    return rc;
}

int muse_aes256_gcm_decrypt(
    const uint8_t key[32],
    const uint8_t iv[12],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *ciphertext,
    size_t ciphertext_len,
    const uint8_t tag[16],
    uint8_t *plaintext
) {
    if (key == NULL || iv == NULL || tag == NULL) {
        return -1;
    }
    if (ciphertext_len > 0 && (ciphertext == NULL || plaintext == NULL)) {
        return -1;
    }
    if (aad_len > 0 && aad == NULL) {
        return -1;
    }

    CCCryptorRef cryptor = NULL;
    if (create_aes256_ecb_cryptor(key, &cryptor) != 0) {
        return -1;
    }

    uint8_t zero[16];
    uint8_t h[16];
    memset(zero, 0, sizeof(zero));
    int rc = aes256_ecb_encrypt_block(cryptor, zero, h);
    if (rc == 0) {
        uint8_t j0[16];
        memcpy(j0, iv, 12);
        j0[12] = 0;
        j0[13] = 0;
        j0[14] = 0;
        j0[15] = 1;

        uint8_t expected_tag[16];
        compute_tag(cryptor, h, j0, aad, aad_len, ciphertext, ciphertext_len, expected_tag);

        uint8_t diff = 0;
        for (int i = 0; i < 16; i++) {
            diff |= (uint8_t)(expected_tag[i] ^ tag[i]);
        }
        if (diff != 0) {
            if (plaintext != NULL && ciphertext_len > 0) {
                memset(plaintext, 0, ciphertext_len);
            }
            rc = -2;
        } else if (ciphertext_len > 0) {
            uint8_t ctr[16];
            memcpy(ctr, j0, sizeof(ctr));
            inc32(ctr);
            rc = gctr(cryptor, ctr, ciphertext, ciphertext_len, plaintext);
        }
    }

    CCCryptorRelease(cryptor);
    return rc;
}
