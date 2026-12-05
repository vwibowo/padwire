package app.deskweave.android;

import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.Handler;
import android.os.Looper;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;

import org.json.JSONObject;

import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.SocketException;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.security.cert.CertificateException;
import java.security.cert.X509Certificate;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509TrustManager;

final class WifiLink {
    static final int PAIR_PORT = 5902;
    static final int VIDEO_PORT = 5903;
    private static final String KEY_ALIAS = "PadWire.wifi.pairing";
    private static final byte[] MAC_CONFIRM = bytes("PadWire Mac confirmation v1");
    private static final byte[] TABLET_CONFIRM = bytes("PadWire Tablet confirmation v1");
    private static final byte[] PAIR_KEY = bytes("PadWire pairing payload v1");
    private static final byte[] SESSION_LABEL = bytes("PadWire session v1");

    interface DiscoveryCallback { void onChanged(); }

    static final class Service {
        final String macId;
        final String name;
        final String host;
        final int port;

        Service(String macId, String name, String host, int port) {
            this.macId = macId;
            this.name = name;
            this.host = host;
            this.port = port;
        }
    }

    static final class Pairing {
        final String macId;
        final String tabletId;
        final String host;
        final byte[] pin;
        final byte[] credential;

        Pairing(String macId, String tabletId, String host, byte[] pin, byte[] credential) {
            this.macId = macId;
            this.tabletId = tabletId;
            this.host = host;
            this.pin = pin;
            this.credential = credential;
        }
    }

    private final Activity activity;
    private final SharedPreferences preferences;
    private final NsdManager discovery;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Map<String, Service> pairingServices = new HashMap<>();
    private final Map<String, Service> videoServices = new HashMap<>();
    private NsdManager.DiscoveryListener pairListener;
    private NsdManager.DiscoveryListener videoListener;
    private DiscoveryCallback callback;

    WifiLink(Activity activity) {
        this.activity = activity;
        preferences = activity.getSharedPreferences("padwire_wifi", Context.MODE_PRIVATE);
        discovery = (NsdManager) activity.getSystemService(Context.NSD_SERVICE);
    }

    synchronized List<Service> pairingServices() {
        return new ArrayList<>(pairingServices.values());
    }

    synchronized Pairing savedPairing() {
        try {
            String encoded = preferences.getString("pairing", null);
            if (encoded == null) return null;
            byte[] joined = Base64.decode(encoded, Base64.NO_WRAP);
            if (joined.length < 13) return null;
            byte[] nonce = Arrays.copyOfRange(joined, 0, 12);
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE, secretKey(), new GCMParameterSpec(128, nonce));
            JSONObject object = new JSONObject(new String(
                    cipher.doFinal(joined, 12, joined.length - 12), StandardCharsets.UTF_8
            ));
            return new Pairing(
                    object.getString("mac"), object.getString("tablet"),
                    object.getString("host"),
                    Base64.decode(object.getString("pin"), Base64.NO_WRAP),
                    Base64.decode(object.getString("credential"), Base64.NO_WRAP)
            );
        } catch (Exception ignored) {
            return null;
        }
    }

    synchronized void forget() {
        preferences.edit().remove("pairing").apply();
        try {
            KeyStore store = KeyStore.getInstance("AndroidKeyStore");
            store.load(null);
            store.deleteEntry(KEY_ALIAS);
        } catch (Exception ignored) { }
    }

    void startDiscovery(DiscoveryCallback callback) {
        this.callback = callback;
        if (discovery == null || pairListener != null) return;
        pairListener = listener("_padwire-pair._tcp.", pairingServices);
        videoListener = listener("_padwire._tcp.", videoServices);
        try {
            discovery.discoverServices("_padwire-pair._tcp.", NsdManager.PROTOCOL_DNS_SD,
                    pairListener);
            discovery.discoverServices("_padwire._tcp.", NsdManager.PROTOCOL_DNS_SD,
                    videoListener);
        } catch (RuntimeException error) {
            stopDiscovery();
        }
    }

    void stopDiscovery() {
        if (discovery == null) return;
        try { if (pairListener != null) discovery.stopServiceDiscovery(pairListener); }
        catch (RuntimeException ignored) { }
        try { if (videoListener != null) discovery.stopServiceDiscovery(videoListener); }
        catch (RuntimeException ignored) { }
        pairListener = null;
        videoListener = null;
    }

    private NsdManager.DiscoveryListener listener(
            String type, Map<String, Service> services
    ) {
        return new NsdManager.DiscoveryListener() {
            @Override public void onDiscoveryStarted(String serviceType) { }
            @Override public void onDiscoveryStopped(String serviceType) { }
            @Override public void onStartDiscoveryFailed(String serviceType, int errorCode) { }
            @Override public void onStopDiscoveryFailed(String serviceType, int errorCode) { }

            @Override public void onServiceFound(NsdServiceInfo found) {
                String name = found.getServiceName();
                if (!name.startsWith("PadWire-")) return;
                discovery.resolveService(found, new NsdManager.ResolveListener() {
                    @Override public void onResolveFailed(NsdServiceInfo info, int code) { }

                    @Override public void onServiceResolved(NsdServiceInfo resolved) {
                        String id = name.substring("PadWire-".length()).toLowerCase();
                        try { UUID.fromString(id); }
                        catch (IllegalArgumentException error) { return; }
                        if (resolved.getHost() == null) return;
                        Service service = new Service(id, name,
                                resolved.getHost().getHostAddress(), resolved.getPort());
                        synchronized (WifiLink.this) { services.put(id, service); }
                        main.post(() -> { if (WifiLink.this.callback != null)
                            WifiLink.this.callback.onChanged(); });
                    }
                });
            }

            @Override public void onServiceLost(NsdServiceInfo lost) {
                String name = lost.getServiceName();
                if (name.startsWith("PadWire-")) {
                    synchronized (WifiLink.this) {
                        services.remove(name.substring("PadWire-".length()).toLowerCase());
                    }
                    main.post(() -> { if (WifiLink.this.callback != null)
                        WifiLink.this.callback.onChanged(); });
                }
            }
        };
    }

    Pairing pair(Service service, String code) throws Exception {
        if (!code.matches("[0-9]{8}")) throw new IOException("Enter the eight-digit code.");
        String tabletId = UUID.randomUUID().toString();
        long state = PadWireCrypto.begin(false, code, service.macId, tabletId);
        if (state == 0) throw new IOException("Secure pairing could not start.");
        try (Socket socket = new Socket()) {
            socket.connect(new InetSocketAddress(service.host, service.port), 5000);
            socket.setSoTimeout(7000);
            socket.setTcpNoDelay(true);
            OutputStream output = socket.getOutputStream();
            DataInputStream input = new DataInputStream(socket.getInputStream());
            byte[] tabletMessage = PadWireCrypto.message(state);
            if (tabletMessage == null) throw new IOException("Secure pairing failed.");
            output.write(bytes(tabletId));
            output.write(tabletMessage);
            output.flush();
            byte[] macMessage = new byte[32], macProof = new byte[32];
            input.readFully(macMessage);
            input.readFully(macProof);
            byte[] shared = PadWireCrypto.finish(state, macMessage);
            if (shared == null) throw new IOException("Secure pairing failed.");
            byte[] transcript = concat(bytes(service.macId), bytes(tabletId),
                    macMessage, tabletMessage);
            byte[] expectedMac = PadWireCrypto.hmac(shared, concat(MAC_CONFIRM, transcript));
            if (expectedMac == null || !MessageDigest.isEqual(macProof, expectedMac)) {
                throw new IOException("The pairing code does not match.");
            }
            byte[] tabletProof = PadWireCrypto.hmac(shared,
                    concat(TABLET_CONFIRM, transcript));
            if (tabletProof == null) throw new IOException("Secure pairing failed.");
            output.write(tabletProof);
            output.flush();
            byte[] sealed = new byte[128];
            input.readFully(sealed);
            byte[] payload = PadWireCrypto.open(
                    PadWireCrypto.hmac(shared, PAIR_KEY),
                    Arrays.copyOfRange(sealed, 0, 12),
                    Arrays.copyOfRange(sealed, 12, sealed.length)
            );
            if (payload == null || payload.length != 100 ||
                !service.macId.equals(new String(payload, 64, 36, StandardCharsets.UTF_8))) {
                throw new IOException("The Mac's pairing identity did not match.");
            }
            Pairing pairing = new Pairing(service.macId, tabletId, service.host,
                    Arrays.copyOfRange(payload, 32, 64),
                    Arrays.copyOfRange(payload, 0, 32));
            save(pairing);
            return pairing;
        } catch (EOFException | SocketException error) {
            throw new IOException(
                    "Pairing is no longer available. Generate a new code on the Mac.",
                    error);
        } finally {
            PadWireCrypto.release(state);
        }
    }

    Socket connectVideo(Pairing pairing) throws Exception {
        Service service;
        synchronized (this) { service = videoServices.get(pairing.macId); }
        String host = service == null ? pairing.host : service.host;
        int port = service == null ? VIDEO_PORT : service.port;
        SSLContext context = SSLContext.getInstance("TLS");
        context.init(null, new TrustManager[]{new PinnedTrust(pairing.pin)}, new SecureRandom());
        SSLSocket socket = (SSLSocket) context.getSocketFactory().createSocket();
        try {
            socket.connect(new InetSocketAddress(host, port), 5000);
            socket.setSoTimeout(7000);
            socket.setTcpNoDelay(true);
            socket.setEnabledProtocols(Arrays.stream(socket.getSupportedProtocols())
                    .filter(value -> value.equals("TLSv1.3") || value.equals("TLSv1.2"))
                    .toArray(String[]::new));
            socket.startHandshake();
            byte[] nonce = new byte[32];
            new DataInputStream(socket.getInputStream()).readFully(nonce);
            byte[] proof = PadWireCrypto.hmac(pairing.credential,
                    concat(SESSION_LABEL, nonce, bytes(pairing.tabletId),
                            bytes(pairing.macId)));
            if (proof == null) throw new IOException("Secure authentication failed.");
            socket.getOutputStream().write(concat(bytes(pairing.tabletId), proof));
            socket.getOutputStream().flush();
            socket.setSoTimeout(20);
            if (!host.equals(pairing.host)) {
                save(new Pairing(pairing.macId, pairing.tabletId, host,
                        pairing.pin, pairing.credential));
            }
            return socket;
        } catch (Exception error) {
            socket.close();
            throw error;
        }
    }

    private synchronized void save(Pairing pairing) throws Exception {
        JSONObject object = new JSONObject();
        object.put("mac", pairing.macId);
        object.put("tablet", pairing.tabletId);
        object.put("host", pairing.host);
        object.put("pin", Base64.encodeToString(pairing.pin, Base64.NO_WRAP));
        object.put("credential", Base64.encodeToString(pairing.credential, Base64.NO_WRAP));
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, secretKey());
        byte[] encrypted = cipher.doFinal(object.toString().getBytes(StandardCharsets.UTF_8));
        preferences.edit().putString("pairing", Base64.encodeToString(
                concat(cipher.getIV(), encrypted), Base64.NO_WRAP
        )).apply();
    }

    private SecretKey secretKey() throws Exception {
        KeyStore store = KeyStore.getInstance("AndroidKeyStore");
        store.load(null);
        KeyStore.Entry entry = store.getEntry(KEY_ALIAS, null);
        if (entry instanceof KeyStore.SecretKeyEntry) {
            return ((KeyStore.SecretKeyEntry) entry).getSecretKey();
        }
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES,
                "AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build());
        return generator.generateKey();
    }

    private static final class PinnedTrust implements X509TrustManager {
        private final byte[] expectedPin;

        PinnedTrust(byte[] expectedPin) { this.expectedPin = expectedPin; }

        @Override public void checkClientTrusted(X509Certificate[] chain, String authType)
                throws CertificateException {
            throw new CertificateException("PadWire tablet does not accept client certificates.");
        }

        @Override public void checkServerTrusted(X509Certificate[] chain, String authType)
                throws CertificateException {
            if (chain == null || chain.length == 0) {
                throw new CertificateException("Missing PadWire Mac identity.");
            }
            chain[0].checkValidity();
            try {
                byte[] actual = MessageDigest.getInstance("SHA-256")
                        .digest(chain[0].getPublicKey().getEncoded());
                if (!MessageDigest.isEqual(expectedPin, actual)) {
                    throw new CertificateException("Mac identity changed. Pair again.");
                }
            } catch (java.security.NoSuchAlgorithmException error) {
                throw new CertificateException(error);
            }
        }

        @Override public X509Certificate[] getAcceptedIssuers() {
            return new X509Certificate[0];
        }

    }

    private static byte[] bytes(String value) {
        return value.getBytes(StandardCharsets.UTF_8);
    }

    private static byte[] concat(byte[]... parts) {
        int count = 0;
        for (byte[] part : parts) count += part.length;
        byte[] result = new byte[count];
        int position = 0;
        for (byte[] part : parts) {
            System.arraycopy(part, 0, result, position, part.length);
            position += part.length;
        }
        return result;
    }
}
