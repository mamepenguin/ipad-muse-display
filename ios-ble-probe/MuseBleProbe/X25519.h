#ifndef MUSE_X25519_H
#define MUSE_X25519_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* RFC 7748 X25519 scalar multiplication: out = scalar * u. */
void muse_x25519(uint8_t out[32], const uint8_t scalar[32], const uint8_t point[32]);

/* Derive public key from a 32-byte private scalar (basepoint u = 9). */
void muse_x25519_public_key(uint8_t pub[32], const uint8_t priv[32]);

#ifdef __cplusplus
}
#endif

#endif /* MUSE_X25519_H */
