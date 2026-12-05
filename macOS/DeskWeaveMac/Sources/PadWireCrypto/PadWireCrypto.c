#include "PadWireCrypto.h"

#include <openssl/aead.h>
#include <openssl/curve25519.h>
#include <openssl/hmac.h>
#include <openssl/mem.h>
#include <openssl/evp.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

struct PWSpake {
    SPAKE2_CTX *context;
    char code[9];
    int generated;
};

PWSpake *pw_spake_new(int mac_role, const char *code, const char *mac_id,
                      const char *tablet_id) {
    if (!code || !mac_id || !tablet_id || strlen(code) != 8) return NULL;
    for (int i = 0; i < 8; i++) if (code[i] < '0' || code[i] > '9') return NULL;
    char mac_name[128], tablet_name[128];
    if (snprintf(mac_name, sizeof(mac_name), "PadWire/1/Mac/%s", mac_id) >= sizeof(mac_name) ||
        snprintf(tablet_name, sizeof(tablet_name), "PadWire/1/Tablet/%s", tablet_id) >= sizeof(tablet_name)) return NULL;
    PWSpake *state = calloc(1, sizeof(*state));
    if (!state) return NULL;
    memcpy(state->code, code, 8);
    const char *my_name = mac_role ? mac_name : tablet_name;
    const char *their_name = mac_role ? tablet_name : mac_name;
    state->context = SPAKE2_CTX_new(mac_role ? spake2_role_bob : spake2_role_alice,
                                    (const uint8_t *)my_name, strlen(my_name),
                                    (const uint8_t *)their_name, strlen(their_name));
    if (!state->context) { pw_spake_free(state); return NULL; }
    return state;
}

int pw_spake_message(PWSpake *state, uint8_t out[32]) {
    if (!state || state->generated) return 0;
    size_t length = 0;
    int ok = SPAKE2_generate_msg(state->context, out, &length, 32,
                                 (const uint8_t *)state->code, 8);
    state->generated = ok && length == 32;
    return state->generated;
}

int pw_spake_finish(PWSpake *state, const uint8_t peer[32], uint8_t key[64]) {
    if (!state || !state->generated || !peer) return 0;
    size_t length = 0;
    return SPAKE2_process_msg(state->context, key, &length, 64, peer, 32) && length == 64;
}

void pw_spake_free(PWSpake *state) {
    if (!state) return;
    if (state->context) SPAKE2_CTX_free(state->context);
    OPENSSL_cleanse(state, sizeof(*state));
    free(state);
}

int pw_hmac(const uint8_t *key, size_t key_len, const uint8_t *message,
            size_t message_len, uint8_t out[32]) {
    unsigned int length = 0;
    return HMAC(EVP_sha256(), key, (int)key_len, message, message_len, out, &length)
           && length == 32;
}

int pw_seal(const uint8_t key[32], const uint8_t nonce[12],
            const uint8_t *plain, size_t plain_len, uint8_t *sealed,
            size_t *sealed_len) {
    EVP_AEAD_CTX context;
    if (!EVP_AEAD_CTX_init(&context, EVP_aead_aes_256_gcm(), key, 32,
                           EVP_AEAD_DEFAULT_TAG_LENGTH, NULL)) return 0;
    int ok = EVP_AEAD_CTX_seal(&context, sealed, sealed_len, plain_len + 16,
                               nonce, 12, plain, plain_len, NULL, 0);
    EVP_AEAD_CTX_cleanup(&context);
    return ok;
}

int pw_open(const uint8_t key[32], const uint8_t nonce[12],
            const uint8_t *sealed, size_t sealed_len, uint8_t *plain,
            size_t *plain_len) {
    EVP_AEAD_CTX context;
    if (!EVP_AEAD_CTX_init(&context, EVP_aead_aes_256_gcm(), key, 32,
                           EVP_AEAD_DEFAULT_TAG_LENGTH, NULL)) return 0;
    int ok = EVP_AEAD_CTX_open(&context, plain, plain_len, sealed_len,
                               nonce, 12, sealed, sealed_len, NULL, 0);
    EVP_AEAD_CTX_cleanup(&context);
    return ok;
}
