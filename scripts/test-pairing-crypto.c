#include "PadWireCrypto.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static void exchange(const char *tablet_code, const char *tablet_mac_id,
                     unsigned char mac_key[64], unsigned char tablet_key[64]) {
    PWSpake *mac = pw_spake_new(1, "12345678", "mac-1", "tablet-1");
    PWSpake *tablet = pw_spake_new(0, tablet_code, tablet_mac_id, "tablet-1");
    unsigned char mac_message[32], tablet_message[32];
    assert(mac && tablet);
    assert(pw_spake_message(mac, mac_message));
    assert(pw_spake_message(tablet, tablet_message));
    assert(pw_spake_finish(mac, tablet_message, mac_key));
    assert(pw_spake_finish(tablet, mac_message, tablet_key));
    pw_spake_free(mac);
    pw_spake_free(tablet);
}

int main(void) {
    unsigned char mac_key[64], tablet_key[64];
    exchange("12345678", "mac-1", mac_key, tablet_key);
    assert(memcmp(mac_key, tablet_key, 64) == 0);

    unsigned char nonce[12] = {0}, sealed[64], opened[64];
    size_t sealed_len = 0, opened_len = 0;
    const unsigned char plain[] = "paired";
    assert(pw_seal(mac_key, nonce, plain, sizeof(plain), sealed, &sealed_len));
    assert(pw_open(tablet_key, nonce, sealed, sealed_len, opened, &opened_len));
    assert(opened_len == sizeof(plain) && memcmp(plain, opened, opened_len) == 0);
    sealed[0] ^= 1;
    assert(!pw_open(tablet_key, nonce, sealed, sealed_len, opened, &opened_len));

    exchange("87654321", "mac-1", mac_key, tablet_key);
    assert(memcmp(mac_key, tablet_key, 64) != 0);
    exchange("12345678", "mac-2", mac_key, tablet_key);
    assert(memcmp(mac_key, tablet_key, 64) != 0);
    puts("SPAKE2 code and Mac identity binding, plus AES-GCM tamper rejection: passed");
}
