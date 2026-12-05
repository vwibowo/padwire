#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include "PadWireCrypto.h"

JNIEXPORT jlong JNICALL
Java_app_deskweave_android_PadWireCrypto_begin(JNIEnv *env, jclass cls, jboolean mac_role,
                                                jstring code, jstring mac_id, jstring tablet_id) {
    const char *c = (*env)->GetStringUTFChars(env, code, 0);
    const char *m = (*env)->GetStringUTFChars(env, mac_id, 0);
    const char *t = (*env)->GetStringUTFChars(env, tablet_id, 0);
    PWSpake *state = pw_spake_new(mac_role, c, m, t);
    (*env)->ReleaseStringUTFChars(env, code, c);
    (*env)->ReleaseStringUTFChars(env, mac_id, m);
    (*env)->ReleaseStringUTFChars(env, tablet_id, t);
    return (jlong)(uintptr_t)state;
}

JNIEXPORT jbyteArray JNICALL
Java_app_deskweave_android_PadWireCrypto_message(JNIEnv *env, jclass cls, jlong handle) {
    uint8_t message[32];
    if (!pw_spake_message((PWSpake *)(uintptr_t)handle, message)) return NULL;
    jbyteArray result = (*env)->NewByteArray(env, 32);
    if (result) (*env)->SetByteArrayRegion(env, result, 0, 32, (const jbyte *)message);
    return result;
}

JNIEXPORT jbyteArray JNICALL
Java_app_deskweave_android_PadWireCrypto_finish(JNIEnv *env, jclass cls, jlong handle,
                                                 jbyteArray peer_message) {
    if (!peer_message || (*env)->GetArrayLength(env, peer_message) != 32) return NULL;
    uint8_t peer[32], key[64];
    (*env)->GetByteArrayRegion(env, peer_message, 0, 32, (jbyte *)peer);
    if (!pw_spake_finish((PWSpake *)(uintptr_t)handle, peer, key)) return NULL;
    jbyteArray result = (*env)->NewByteArray(env, 64);
    if (result) (*env)->SetByteArrayRegion(env, result, 0, 64, (const jbyte *)key);
    return result;
}

JNIEXPORT void JNICALL
Java_app_deskweave_android_PadWireCrypto_release(JNIEnv *env, jclass cls, jlong handle) {
    pw_spake_free((PWSpake *)(uintptr_t)handle);
}

JNIEXPORT jbyteArray JNICALL
Java_app_deskweave_android_PadWireCrypto_hmac(JNIEnv *env, jclass cls,
                                               jbyteArray key, jbyteArray message) {
    if (!key || !message) return NULL;
    jsize key_len = (*env)->GetArrayLength(env, key);
    jsize message_len = (*env)->GetArrayLength(env, message);
    jbyte *key_bytes = (*env)->GetByteArrayElements(env, key, NULL);
    jbyte *message_bytes = (*env)->GetByteArrayElements(env, message, NULL);
    uint8_t digest[32];
    int ok = pw_hmac((uint8_t *)key_bytes, key_len, (uint8_t *)message_bytes,
                     message_len, digest);
    (*env)->ReleaseByteArrayElements(env, key, key_bytes, JNI_ABORT);
    (*env)->ReleaseByteArrayElements(env, message, message_bytes, JNI_ABORT);
    if (!ok) return NULL;
    jbyteArray result = (*env)->NewByteArray(env, 32);
    if (result) (*env)->SetByteArrayRegion(env, result, 0, 32, (const jbyte *)digest);
    return result;
}

static jbyteArray crypt(JNIEnv *env, jbyteArray key, jbyteArray nonce, jbyteArray input,
                        int encrypt) {
    if (!key || !nonce || !input || (*env)->GetArrayLength(env, key) != 32 ||
        (*env)->GetArrayLength(env, nonce) != 12) return NULL;
    jsize input_len = (*env)->GetArrayLength(env, input);
    if (!encrypt && input_len < 16) return NULL;
    jbyte *key_bytes = (*env)->GetByteArrayElements(env, key, NULL);
    jbyte *nonce_bytes = (*env)->GetByteArrayElements(env, nonce, NULL);
    jbyte *input_bytes = (*env)->GetByteArrayElements(env, input, NULL);
    size_t max_len = (size_t)input_len + (encrypt ? 16 : 0);
    uint8_t *output = malloc(max_len);
    size_t output_len = 0;
    int ok = output && (encrypt
        ? pw_seal((uint8_t *)key_bytes, (uint8_t *)nonce_bytes,
                  (uint8_t *)input_bytes, input_len, output, &output_len)
        : pw_open((uint8_t *)key_bytes, (uint8_t *)nonce_bytes,
                  (uint8_t *)input_bytes, input_len, output, &output_len));
    (*env)->ReleaseByteArrayElements(env, key, key_bytes, JNI_ABORT);
    (*env)->ReleaseByteArrayElements(env, nonce, nonce_bytes, JNI_ABORT);
    (*env)->ReleaseByteArrayElements(env, input, input_bytes, JNI_ABORT);
    jbyteArray result = NULL;
    if (ok) {
        result = (*env)->NewByteArray(env, (jsize)output_len);
        if (result) (*env)->SetByteArrayRegion(env, result, 0, (jsize)output_len,
                                              (const jbyte *)output);
    }
    free(output);
    return result;
}

JNIEXPORT jbyteArray JNICALL
Java_app_deskweave_android_PadWireCrypto_seal(JNIEnv *env, jclass cls, jbyteArray key,
                                               jbyteArray nonce, jbyteArray plain) {
    return crypt(env, key, nonce, plain, 1);
}

JNIEXPORT jbyteArray JNICALL
Java_app_deskweave_android_PadWireCrypto_open(JNIEnv *env, jclass cls, jbyteArray key,
                                               jbyteArray nonce, jbyteArray sealed) {
    return crypt(env, key, nonce, sealed, 0);
}
