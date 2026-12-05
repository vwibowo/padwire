#ifndef PADWIRE_CRYPTO_H
#define PADWIRE_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

typedef struct PWSpake PWSpake;

PWSpake *pw_spake_new(int mac_role, const char *code, const char *mac_id,
                      const char *tablet_id);
int pw_spake_message(PWSpake *state, uint8_t out[32]);
int pw_spake_finish(PWSpake *state, const uint8_t peer[32], uint8_t key[64]);
void pw_spake_free(PWSpake *state);
int pw_hmac(const uint8_t *key, size_t key_len, const uint8_t *message,
            size_t message_len, uint8_t out[32]);
int pw_seal(const uint8_t key[32], const uint8_t nonce[12],
            const uint8_t *plain, size_t plain_len, uint8_t *sealed,
            size_t *sealed_len);
int pw_open(const uint8_t key[32], const uint8_t nonce[12],
            const uint8_t *sealed, size_t sealed_len, uint8_t *plain,
            size_t *plain_len);

#endif
