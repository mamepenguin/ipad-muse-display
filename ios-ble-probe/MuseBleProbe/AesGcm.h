#ifndef MUSE_AES_GCM_H
#define MUSE_AES_GCM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * AES-256-GCM authenticated encryption/decryption (NIST SP 800-38D).
 * Uses Apple CommonCrypto AES-256-ECB as the block primitive.
 *
 * Returns 0 on success, non-zero on invalid arguments or authentication failure.
 * On decryption failure, plaintext buffer is zeroed.
 */
int muse_aes256_gcm_encrypt(
    const uint8_t key[32],
    const uint8_t iv[12],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *plaintext,
    size_t plaintext_len,
    uint8_t *ciphertext,
    uint8_t tag[16]
);

int muse_aes256_gcm_decrypt(
    const uint8_t key[32],
    const uint8_t iv[12],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *ciphertext,
    size_t ciphertext_len,
    const uint8_t tag[16],
    uint8_t *plaintext
);

#ifdef __cplusplus
}
#endif

#endif /* MUSE_AES_GCM_H */
