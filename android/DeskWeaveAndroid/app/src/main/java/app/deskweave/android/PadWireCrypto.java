package app.deskweave.android;

final class PadWireCrypto {
    static {
        System.loadLibrary("padwirecrypto");
    }

    private PadWireCrypto() {}

    static native long begin(boolean macRole, String code, String macId, String tabletId);
    static native byte[] message(long state);
    static native byte[] finish(long state, byte[] peerMessage);
    static native void release(long state);
    static native byte[] hmac(byte[] key, byte[] message);
    static native byte[] seal(byte[] key, byte[] nonce, byte[] plain);
    static native byte[] open(byte[] key, byte[] nonce, byte[] sealed);
}
