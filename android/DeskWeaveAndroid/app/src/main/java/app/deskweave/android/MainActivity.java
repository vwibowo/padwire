package app.deskweave.android;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.graphics.drawable.GradientDrawable;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;
import android.view.Gravity;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.text.InputType;

import java.io.BufferedInputStream;
import java.io.ByteArrayInputStream;
import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.OutputStream;
import java.net.SocketTimeoutException;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Locale;
import java.util.List;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.atomic.AtomicBoolean;

import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

public final class MainActivity extends Activity {
    private static final int DEFAULT_PORT = 5901;
    private static final int STREAM_MAGIC = 0x44573331; // "DW31"
    private static final int PACKET_CONFIGURATION = 1;
    private static final int PACKET_FRAME = 2;
    private static final int PACKET_AUDIO = 3;
    private static final int FLAG_KEY_FRAME = 1;
    private static final int MAX_PAYLOAD_BYTES = 16 * 1024 * 1024;
    private static final byte[] UNSUPPORTED_RATE_FEEDBACK = {
            0x50, 0x57, 0x52, 0x31, 1, 0, 0, 0
    }; // "PWR1", unsupported decoder rate.

    private SurfaceView surfaceView;
    private TabletTouch tabletTouch;
    private LinearLayout controlPanel;
    private Button controlHandle;
    private Button audioButton;
    private FrameLayout waitingPanel;
    private TextView waitingTitle;
    private TextView waitingMessage;
    private Button retryButton;
    private Button wifiButton;
    private WifiLink wifiLink;
    private boolean preferUSB;
    private Button connectButton;
    private TextView statusText;
    private volatile Surface renderSurface;
    private Receiver receiver;
    private String pendingStopMessage;
    private boolean userPaused;
    private boolean tabletAudioMuted;
    private String usbToken;
    private int currentFrameRate;
    private int retryDelayMs = 500;
    private final Handler reconnectHandler = new Handler(Looper.getMainLooper());
    private final Runnable reconnect = () -> {
        if (!userPaused && receiver == null) {
            startConnection();
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        wifiLink = new WifiLink(this);
        usbToken = getIntent().getStringExtra("padwire_usb_token");
        preferUSB = getIntent().getBooleanExtra("padwire_auto_connect", false);
        buildInterface();
        wifiLink.startDiscovery(() -> {
            if (waitingPanel.getVisibility() == View.VISIBLE) updateWifiButton();
        });
        enterImmersiveMode();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        usbToken = intent.getStringExtra("padwire_usb_token");
        if (intent.getBooleanExtra("padwire_auto_connect", false)) {
            userPaused = false;
            preferUSB = true;
            if (receiver != null && receiver.activeWifi) {
                stopReceiver("Switching to USB…");
            }
            if (receiver == null) {
                startConnection();
            }
        }
    }

    private void buildInterface() {
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);

        surfaceView = new SurfaceView(this);
        // Keep the app window transparent over the SurfaceView. A background
        // drawable here can cover the decoder's separate surface on some
        // Android devices, leaving the physical display black even though
        // MediaCodec is producing frames.
        surfaceView.setZOrderOnTop(false);
        surfaceView.getHolder().setFormat(PixelFormat.OPAQUE);
        surfaceView.setClickable(true);
        tabletTouch = new TabletTouch(surfaceView, (type, payload) -> {
            Receiver current = receiver;
            if (current != null) current.sendControl(type, payload);
        });
        surfaceView.getHolder().addCallback(new SurfaceHolder.Callback() {
            @Override
            public void surfaceCreated(SurfaceHolder holder) {
                renderSurface = holder.getSurface();
                if (receiver == null && !userPaused) {
                    surfaceView.post(() -> startConnection());
                }
            }

            @Override
            public void surfaceChanged(
                    SurfaceHolder holder,
                    int format,
                    int width,
                    int height
            ) {
                renderSurface = holder.getSurface();
                if (currentFrameRate > 0) {
                    requestDisplayFrameRate(currentFrameRate);
                }
            }

            @Override
            public void surfaceDestroyed(SurfaceHolder holder) {
                renderSurface = null;
                currentFrameRate = 0;
                connectButton.setEnabled(false);
                if (receiver != null) {
                    stopReceiver("The video surface was closed.");
                }
            }
        });
        root.addView(surfaceView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
        ));

        waitingPanel = new FrameLayout(this);
        waitingPanel.setBackgroundColor(getColor(R.color.screen_background));
        LinearLayout waitingContent = new LinearLayout(this);
        waitingContent.setOrientation(LinearLayout.VERTICAL);
        waitingContent.setGravity(Gravity.CENTER);
        waitingContent.setPadding(dp(30), dp(28), dp(30), dp(28));

        ImageView mark = new ImageView(this);
        mark.setImageResource(R.drawable.padwire_mark);
        mark.setContentDescription(getString(R.string.app_name));
        mark.setPadding(dp(8), dp(8), dp(8), dp(8));
        GradientDrawable markBackground = new GradientDrawable();
        markBackground.setColor(getColor(R.color.icon_background));
        markBackground.setCornerRadius(dp(20));
        mark.setBackground(markBackground);
        waitingContent.addView(mark, new LinearLayout.LayoutParams(dp(84), dp(84)));

        TextView appName = new TextView(this);
        appName.setText(R.string.app_name);
        appName.setTextSize(32);
        appName.setTypeface(null, android.graphics.Typeface.BOLD);
        appName.setTextColor(getColor(R.color.screen_text));
        appName.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams appNameParams = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
        );
        appNameParams.topMargin = dp(18);
        waitingContent.addView(appName, appNameParams);

        waitingTitle = new TextView(this);
        waitingTitle.setText(R.string.waiting_title);
        waitingTitle.setTextSize(22);
        waitingTitle.setTextColor(getColor(R.color.screen_text));
        waitingTitle.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams titleParams = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
        );
        titleParams.topMargin = dp(25);
        waitingContent.addView(waitingTitle, titleParams);

        waitingMessage = new TextView(this);
        waitingMessage.setText(R.string.waiting);
        waitingMessage.setTextSize(16);
        waitingMessage.setTextColor(getColor(R.color.screen_muted));
        waitingMessage.setGravity(Gravity.CENTER);
        waitingMessage.setLineSpacing(dp(3), 1);
        LinearLayout.LayoutParams messageParams = new LinearLayout.LayoutParams(
                dp(420), LinearLayout.LayoutParams.WRAP_CONTENT
        );
        messageParams.topMargin = dp(10);
        waitingContent.addView(waitingMessage, messageParams);

        retryButton = new Button(this);
        retryButton.setText(R.string.retry);
        retryButton.setAllCaps(false);
        retryButton.setTextColor(Color.WHITE);
        retryButton.setBackgroundTintList(ColorStateList.valueOf(getColor(R.color.accent)));
        retryButton.setOnClickListener(view -> {
            userPaused = false;
            reconnectHandler.removeCallbacks(reconnect);
            startConnection();
        });
        LinearLayout.LayoutParams retryParams = new LinearLayout.LayoutParams(dp(210), dp(52));
        retryParams.topMargin = dp(24);
        waitingContent.addView(retryButton, retryParams);

        wifiButton = new Button(this);
        wifiButton.setAllCaps(false);
        wifiButton.setTextColor(getColor(R.color.screen_text));
        wifiButton.setOnClickListener(view -> showWifiOptions());
        LinearLayout.LayoutParams wifiParams = new LinearLayout.LayoutParams(dp(260), dp(52));
        wifiParams.topMargin = dp(10);
        waitingContent.addView(wifiButton, wifiParams);
        updateWifiButton();

        FrameLayout.LayoutParams waitingParams = new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER
        );
        waitingPanel.addView(waitingContent, waitingParams);
        root.addView(waitingPanel, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
        ));

        controlPanel = new LinearLayout(this);
        controlPanel.setOrientation(LinearLayout.HORIZONTAL);
        controlPanel.setGravity(Gravity.CENTER_VERTICAL);
        controlPanel.setPadding(dp(16), dp(8), dp(8), dp(8));
        GradientDrawable panelBackground = new GradientDrawable();
        panelBackground.setColor(getColor(R.color.stream_overlay));
        panelBackground.setCornerRadius(dp(16));
        controlPanel.setBackground(panelBackground);
        controlPanel.setVisibility(View.INVISIBLE);

        statusText = new TextView(this);
        statusText.setText(R.string.connected);
        statusText.setTextColor(getColor(R.color.stream_text));
        statusText.setTextSize(14);
        statusText.setPadding(0, 0, dp(16), 0);
        controlPanel.addView(statusText);

        connectButton = new Button(this);
        connectButton.setText(R.string.disconnect);
        connectButton.setAllCaps(false);
        connectButton.setMinHeight(dp(48));
        connectButton.setOnClickListener(view -> toggleConnection());
        controlPanel.addView(connectButton);

        audioButton = new Button(this);
        audioButton.setAllCaps(false);
        audioButton.setText("Mute audio");
        audioButton.setMinHeight(dp(48));
        audioButton.setOnClickListener(view -> {
            tabletAudioMuted = !tabletAudioMuted;
            audioButton.setText(tabletAudioMuted ? "Unmute audio" : "Mute audio");
            Receiver current = receiver;
            if (current != null) current.setAudioMuted(tabletAudioMuted);
        });
        controlPanel.addView(audioButton);

        FrameLayout.LayoutParams panelParams = new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP | Gravity.END
        );
        panelParams.setMargins(dp(20), dp(18), dp(20), 0);
        root.addView(controlPanel, panelParams);

        controlHandle = new Button(this);
        controlHandle.setText("⋮");
        controlHandle.setContentDescription("PadWire controls");
        controlHandle.setAllCaps(false);
        controlHandle.setVisibility(View.INVISIBLE);
        controlHandle.setOnClickListener(view -> controlPanel.setVisibility(
                controlPanel.getVisibility() == View.VISIBLE ? View.INVISIBLE : View.VISIBLE));
        FrameLayout.LayoutParams handleParams = new FrameLayout.LayoutParams(
                dp(48), dp(48), Gravity.TOP | Gravity.START);
        handleParams.setMargins(dp(12), dp(18), 0, 0);
        root.addView(controlHandle, handleParams);

        setContentView(root);
    }

    private void toggleConnection() {
        if (receiver != null) {
            userPaused = true;
            reconnectHandler.removeCallbacks(reconnect);
            stopReceiver("Disconnected.");
            return;
        }
        userPaused = false;
        startConnection();
    }

    private void startConnection() {
        if (receiver != null || userPaused) {
            return;
        }
        Surface surface = renderSurface;
        if (surface == null || !surface.isValid()) {
            showWaiting("Preparing the display", "Waiting for the tablet screen to be ready.");
            scheduleReconnect();
            return;
        }

        reconnectHandler.removeCallbacks(reconnect);
        WifiLink.Pairing pairing = wifiLink.savedPairing();
        boolean useWifi = !preferUSB && pairing != null;
        showWaiting("Connecting to your Mac", useWifi
                ? "Checking USB, then connecting securely over local Wi-Fi…"
                : "Keep the USB cable connected. PadWire will open the display automatically.");
        pendingStopMessage = null;
        receiver = new Receiver(useWifi
                ? new Endpoint(pairing)
                : new Endpoint("127.0.0.1", DEFAULT_PORT), surface, usbToken);
        receiver.start();
    }

    private void showWaiting(String title, String message) {
        waitingTitle.setText(title);
        waitingMessage.setText(message);
        waitingPanel.setVisibility(View.VISIBLE);
        controlPanel.setVisibility(View.INVISIBLE);
        controlHandle.setVisibility(View.INVISIBLE);
        updateWifiButton();
    }

    private void updateWifiButton() {
        if (wifiButton == null || wifiLink == null) return;
        wifiButton.setText(wifiLink.savedPairing() == null
                ? "Pair over Wi-Fi…" : "Wi-Fi pairing options…");
    }

    private void showWifiOptions() {
        WifiLink.Pairing saved = wifiLink.savedPairing();
        if (saved == null) {
            chooseMac();
            return;
        }
        new AlertDialog.Builder(this)
                .setTitle("Wi-Fi pairing")
                .setMessage("Paired with Mac " + saved.macId + ".")
                .setPositiveButton("Connect (USB preferred)", (dialog, which) -> {
                    preferUSB = false;
                    userPaused = false;
                    if (receiver != null) stopReceiver("Switching to Wi-Fi…");
                    else startConnection();
                })
                .setNeutralButton("Pair another Mac", (dialog, which) -> chooseMac())
                .setNegativeButton("Forget pairing", (dialog, which) -> {
                    wifiLink.forget();
                    updateWifiButton();
                    if (receiver != null && receiver.endpoint.wifi) {
                        stopReceiver("Wi-Fi pairing removed.");
                    }
                }).show();
    }

    private void chooseMac() {
        List<WifiLink.Service> found = wifiLink.pairingServices();
        String[] choices = new String[found.size() + 1];
        for (int i = 0; i < found.size(); i++) {
            choices[i] = "PadWire Mac · " + found.get(i).host;
        }
        choices[found.size()] = "Enter address manually…";
        new AlertDialog.Builder(this)
                .setTitle("Select a Mac")
                .setItems(choices, (dialog, which) -> {
                    if (which < found.size()) enterCode(found.get(which));
                    else enterManualAddress();
                })
                .setNegativeButton("Cancel", null).show();
    }

    private void enterManualAddress() {
        LinearLayout fields = new LinearLayout(this);
        fields.setOrientation(LinearLayout.VERTICAL);
        fields.setPadding(dp(24), dp(8), dp(24), 0);
        EditText host = new EditText(this);
        host.setHint("Mac local address, e.g. 192.168.1.20");
        host.setSingleLine(true);
        fields.addView(host);
        EditText identity = new EditText(this);
        identity.setHint("Mac identity shown in PadWire");
        identity.setSingleLine(true);
        fields.addView(identity);
        new AlertDialog.Builder(this).setTitle("Mac address")
                .setView(fields)
                .setPositiveButton("Continue", (dialog, which) -> {
                    String id = identity.getText().toString().trim().toLowerCase(Locale.US);
                    String address = host.getText().toString().trim();
                    try { java.util.UUID.fromString(id); }
                    catch (IllegalArgumentException error) {
                        showPairingError("Enter the full Mac identity shown in PadWire.");
                        return;
                    }
                    if (address.isEmpty()) {
                        showPairingError("Enter the Mac's local address.");
                        return;
                    }
                    enterCode(new WifiLink.Service(id, "PadWire-" + id,
                            address, WifiLink.PAIR_PORT));
                })
                .setNegativeButton("Cancel", null).show();
    }

    private void enterCode(WifiLink.Service service) {
        EditText entry = new EditText(this);
        entry.setInputType(InputType.TYPE_CLASS_NUMBER
                | InputType.TYPE_NUMBER_FLAG_DECIMAL);
        entry.setSingleLine(true);
        entry.setHint("8-digit code");
        entry.setFilters(new android.text.InputFilter[]{new android.text.InputFilter.LengthFilter(8)});
        LinearLayout container = new LinearLayout(this);
        container.setPadding(dp(24), dp(8), dp(24), 0);
        container.addView(entry, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT));
        new AlertDialog.Builder(this).setTitle("Pair with PadWire Mac")
                .setMessage("Enter the one-time code displayed on your Mac.")
                .setView(container)
                .setPositiveButton("Pair", (dialog, which) -> {
                    String code = entry.getText().toString().trim();
                    if (!code.matches("[0-9]{8}")) {
                        showPairingError("Enter all eight digits of the code.");
                        return;
                    }
                    showWaiting("Pairing securely", "Checking the one-time code…");
                    new Thread(() -> {
                        try {
                            wifiLink.pair(service, code);
                            runOnUiThread(() -> {
                                updateWifiButton();
                                preferUSB = false;
                                userPaused = false;
                                if (receiver != null) stopReceiver("Switching to Wi-Fi…");
                                else startConnection();
                            });
                        } catch (Exception error) {
                            runOnUiThread(() -> showPairingError(error.getLocalizedMessage()));
                        }
                    }, "PadWirePairing").start();
                })
                .setNegativeButton("Cancel", null).show();
    }

    private void showPairingError(String message) {
        new AlertDialog.Builder(this).setTitle("Could not pair")
                .setMessage(message == null ? "Check the code and Mac address." : message)
                .setPositiveButton("OK", null).show();
        showWaiting("Connect your Mac", "Pair over Wi-Fi or connect a USB cable.");
    }

    private void scheduleReconnect() {
        if (userPaused || isFinishing() || isDestroyed()) {
            return;
        }
        reconnectHandler.removeCallbacks(reconnect);
        reconnectHandler.postDelayed(reconnect, retryDelayMs);
        retryDelayMs = Math.min(retryDelayMs * 2, 5000);
    }

    private void stopReceiver(String message) {
        Receiver current = receiver;
        if (current == null || pendingStopMessage != null) {
            return;
        }
        pendingStopMessage = message;
        connectButton.setEnabled(false);
        statusText.setText("Disconnecting…");
        current.close();
    }

    private void onConnected(Receiver source) {
        if (receiver != source) {
            return;
        }
        showWaiting("Starting your display", source.activeWifi
                ? "Secure Wi-Fi connection is ready. Waiting for the first image…"
                : "The USB connection is ready. Waiting for the first image…");
    }

    private void onVideoConfigured(
            Receiver source,
            VideoConfiguration configuration,
            String decoderName
    ) {
        if (receiver != source) {
            return;
        }
        retryDelayMs = 500;
        currentFrameRate = configuration.framesPerSecond;
        tabletTouch.setVideoSize(configuration.width, configuration.height);
        requestDisplayFrameRate(currentFrameRate);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        statusText.setText(configuration.width + "×" + configuration.height
                + " · " + configuration.framesPerSecond + " fps");
        waitingPanel.setVisibility(View.INVISIBLE);
        controlPanel.setVisibility(View.VISIBLE);
        controlHandle.setVisibility(View.VISIBLE);
        controlPanel.postDelayed(() -> {
            if (receiver == source && waitingPanel.getVisibility() != View.VISIBLE) {
                controlPanel.setVisibility(View.INVISIBLE);
            }
        }, 1500);
    }

    private void onStatistics(Receiver source, String statistics) {
        if (receiver == source && controlPanel.getVisibility() == View.VISIBLE) {
            statusText.setText(statistics);
        }
    }

    private void onConnectionEnded(Receiver source, String message) {
        if (receiver != source || isFinishing() || isDestroyed()) {
            return;
        }
        receiver = null;
        tabletTouch.reset();
        tabletTouch.setVideoSize(0, 0);
        if (!source.activeWifi) preferUSB = false;
        currentFrameRate = 0;
        requestDisplayFrameRate(0);
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        connectButton.setEnabled(true);
        String ended = pendingStopMessage != null
                ? pendingStopMessage : message != null ? message : "The Mac ended the stream.";
        pendingStopMessage = null;
        if (userPaused) {
            showWaiting("Display disconnected", "Tap Retry now to connect again.");
        } else {
            showWaiting("Reconnecting to your Mac",
                    ended + " Check PadWire on your Mac.");
            scheduleReconnect();
        }
    }

    @SuppressWarnings("deprecation")
    private void enterImmersiveMode() {
        getWindow().getDecorView().setSystemUiVisibility(
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                        | View.SYSTEM_UI_FLAG_FULLSCREEN
                        | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                        | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_LAYOUT_STABLE
        );
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private void requestDisplayFrameRate(int rate) {
        Surface surface = renderSurface;
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R
                || surface == null || !surface.isValid()) {
            return;
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                surface.setFrameRate(
                        rate,
                        Surface.FRAME_RATE_COMPATIBILITY_DEFAULT,
                        Surface.CHANGE_FRAME_RATE_ALWAYS
                );
            } else {
                surface.setFrameRate(rate, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT);
            }
        } catch (IllegalArgumentException | IllegalStateException ignored) {
            // Some Android variants reject a rate hint; decoding still works.
        }
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) {
            enterImmersiveMode();
        }
    }

    @Override
    protected void onDestroy() {
        reconnectHandler.removeCallbacks(reconnect);
        wifiLink.stopDiscovery();
        if (receiver != null) {
            receiver.close();
            receiver = null;
        }
        super.onDestroy();
    }

    private final class Receiver extends Thread {
        private final Endpoint endpoint;
        private final Surface surface;
        private final String usbTokenHex;
        private final AtomicBoolean running = new AtomicBoolean(true);
        private final ArrayBlockingQueue<byte[]> outgoing = new ArrayBlockingQueue<>(32);
        private volatile Socket socket;
        private volatile boolean activeWifi;
        private volatile Thread writer;
        private volatile TabletAudio audio;

        Receiver(Endpoint endpoint, Surface surface, String usbTokenHex) {
            super("DeskWeaveH264Receiver");
            this.endpoint = endpoint;
            this.surface = surface;
            this.usbTokenHex = usbTokenHex;
        }

        @Override
        public void run() {
            H264Decoder decoder = new H264Decoder(surface);
            String endMessage = null;
            try (Socket activeSocket = openSocket()) {
                socket = activeSocket;
                if (!running.get()) throw new EOFException();
                activeSocket.setTcpNoDelay(true);
                activeSocket.setReceiveBufferSize(4 * 1024 * 1024);
                activeSocket.setSoTimeout(20);
                startWriter(activeSocket);
                sendControl(0, new byte[0]);
                sendControl(4, new byte[]{(byte) (tabletAudioMuted ? 0 : 1)});
                TabletAudio playback = new TabletAudio(tabletAudioMuted);
                audio = playback;
                playback.start();

                runOnUiThread(() -> onConnected(this));

                try (DataInputStream input = new DataInputStream(
                        new BufferedInputStream(activeSocket.getInputStream(), 4 * 1024 * 1024)
                )) {
                    long reportStartedAt = SystemClock.elapsedRealtime();
                    int receivedFrames = 0;
                    int renderedFrames = 0;
                    int droppedFrames = 0;
                    long bytes = 0;
                    byte[] header = new byte[20];

                    while (running.get()) {
                        renderedFrames += readFullyWithDrain(input, header, decoder);
                        DataInputStream packetHeader = new DataInputStream(
                                new ByteArrayInputStream(header)
                        );
                        int magic = packetHeader.readInt();
                        if (magic != STREAM_MAGIC) {
                            throw new IOException(
                                    String.format(
                                            Locale.US,
                                            "Incompatible display stream "
                                                    + "(received 0x%08X). Update "
                                                    + "PadWire on the Mac and tablet.",
                                            magic
                                    )
                            );
                        }

                        int packetType = packetHeader.readUnsignedByte();
                        int flags = packetHeader.readUnsignedByte();
                        packetHeader.readUnsignedShort(); // Reserved.
                        int payloadLength = packetHeader.readInt();
                        long presentationTimeMicroseconds = packetHeader.readLong();

                        if (payloadLength <= 0 || payloadLength > MAX_PAYLOAD_BYTES) {
                            throw new IOException(
                                    "Invalid packet size: " + payloadLength
                            );
                        }

                        byte[] payload = new byte[payloadLength];
                        renderedFrames += readFullyWithDrain(input, payload, decoder);
                        bytes += 20L + payloadLength;

                        if (packetType == PACKET_CONFIGURATION) {
                            VideoConfiguration configuration =
                                    VideoConfiguration.parse(payload);
                            String decoderName;
                            try {
                                decoderName = decoder.configure(configuration);
                            } catch (IOException | RuntimeException error) {
                                sendUnsupportedRate(activeSocket);
                                throw error;
                            }
                            runOnUiThread(() -> onVideoConfigured(
                                    this,
                                    configuration,
                                    decoderName
                            ));
                            continue;
                        }

                        if (packetType == PACKET_AUDIO) {
                            playback.offer(payload);
                            continue;
                        }

                        if (packetType != PACKET_FRAME || !decoder.isConfigured()) {
                            continue;
                        }

                        boolean keyFrame = (flags & FLAG_KEY_FRAME) != 0;
                        receivedFrames++;
                        H264Decoder.DecodeResult result = decoder.queueFrame(
                                payload,
                                presentationTimeMicroseconds,
                                keyFrame
                        );
                        renderedFrames += result.renderedFrames;
                        if (!result.accepted) {
                            droppedFrames++;
                        }

                        long now = SystemClock.elapsedRealtime();
                        long elapsed = now - reportStartedAt;
                        if (elapsed >= 1000) {
                            double seconds = elapsed / 1000.0;
                            int receivedFps = (int) Math.round(receivedFrames / seconds);
                            int displayFps = (int) Math.round(renderedFrames / seconds);
                            double megabits = bytes * 8.0 / seconds / 1_000_000.0;
                            String statistics = String.format(
                                    Locale.US,
                                    "%d received • %d displayed • %.1f Mbit/s • %d dropped",
                                    receivedFps,
                                    displayFps,
                                    megabits,
                                    droppedFrames
                            );
                            runOnUiThread(() -> onStatistics(this, statistics));
                            receivedFrames = 0;
                            renderedFrames = 0;
                            droppedFrames = 0;
                            bytes = 0;
                            reportStartedAt = now;
                        }
                    }
                }
            } catch (EOFException error) {
                if (running.get()) {
                    endMessage = "The Mac ended the stream.";
                }
            } catch (Exception error) {
                if (running.get()) {
                    Log.w("PadWire", "Display connection failed", error);
                    endMessage = "Failed: " + error.getLocalizedMessage();
                }
            } finally {
                try {
                    if (audio != null) audio.close();
                    Thread outputWriter = writer;
                    if (outputWriter != null) outputWriter.interrupt();
                    decoder.release();
                } finally {
                    socket = null;
                    String message = endMessage;
                    runOnUiThread(() -> onConnectionEnded(this, message));
                }
            }
        }

        private Socket openSocket() throws Exception {
            if (endpoint.wifi) {
                // ADB reverse exposes this loopback port only while the USB
                // cable is connected. Prefer it before opening Wi-Fi TLS.
                if (usbTokenHex != null) {
                    Socket usb = new Socket();
                    try {
                        usb.connect(new InetSocketAddress("127.0.0.1", DEFAULT_PORT), 300);
                        authenticateUSB(usb);
                        activeWifi = false;
                        return usb;
                    } catch (Exception unavailable) {
                        usb.close();
                    }
                }
                activeWifi = true;
                return wifiLink.connectVideo(endpoint.pairing);
            }
            Socket usb = new Socket();
            try {
                usb.connect(new InetSocketAddress(endpoint.host, endpoint.port), 5000);
                authenticateUSB(usb);
                activeWifi = false;
                return usb;
            } catch (Exception error) {
                usb.close();
                throw error;
            }
        }

        private void authenticateUSB(Socket usb) throws Exception {
            if (usbTokenHex == null || !usbTokenHex.matches("[0-9a-fA-F]{64}")) {
                throw new IOException("Open PadWire from the Mac to authorize USB input.");
            }
            byte[] secret = new byte[32];
            for (int i = 0; i < secret.length; i++) {
                secret[i] = (byte) Integer.parseInt(usbTokenHex.substring(i * 2, i * 2 + 2), 16);
            }
            usb.setSoTimeout(5000);
            byte[] challenge = new byte[32];
            new DataInputStream(usb.getInputStream()).readFully(challenge);
            Mac hmac = Mac.getInstance("HmacSHA256");
            hmac.init(new SecretKeySpec(secret, "HmacSHA256"));
            hmac.update("PadWire USB 0.5".getBytes(StandardCharsets.UTF_8));
            hmac.update(challenge);
            usb.getOutputStream().write(hmac.doFinal());
            usb.getOutputStream().flush();
        }

        private void startWriter(Socket activeSocket) throws IOException {
            OutputStream output = activeSocket.getOutputStream();
            Thread thread = new Thread(() -> {
                try {
                    while (running.get()) {
                        byte[] packet = outgoing.take();
                        output.write(packet);
                        output.flush();
                    }
                } catch (InterruptedException ignored) {
                    // Receiver closed.
                } catch (IOException error) {
                    if (running.get()) Log.w("PadWire", "Input channel ended", error);
                }
            }, "PadWireInputSender");
            writer = thread;
            thread.start();
        }

        void sendControl(int type, byte[] payload) {
            if (!running.get() || payload.length > 256) return;
            ByteBuffer packet = ByteBuffer.allocate(8 + payload.length);
            packet.put(new byte[]{0x50, 0x57, 0x52, 0x32}); // PWR2
            packet.put((byte) type).put((byte) 0).putShort((short) payload.length);
            packet.put(payload);
            if (!outgoing.offer(packet.array())) {
                outgoing.clear();
                outgoing.offer(packet.array());
            }
        }

        void setAudioMuted(boolean muted) {
            TabletAudio playback = audio;
            if (playback != null) playback.setMuted(muted);
            sendControl(4, new byte[]{(byte) (muted ? 0 : 1)});
        }

        private void sendUnsupportedRate(Socket activeSocket) {
            outgoing.offer(UNSUPPORTED_RATE_FEEDBACK);
        }

        private int readFullyWithDrain(
                DataInputStream input,
                byte[] buffer,
                H264Decoder decoder
        ) throws IOException {
            int offset = 0;
            int rendered = 0;
            while (offset < buffer.length && running.get()) {
                try {
                    int count = input.read(buffer, offset, buffer.length - offset);
                    if (count < 0) {
                        throw new EOFException();
                    }
                    offset += count;
                } catch (SocketTimeoutException ignored) {
                    // The Mac may send no more frames until the next keystroke.
                    // Render any frame the decoder finished during that pause.
                    rendered += decoder.drainPendingOutput();
                }
            }
            if (!running.get()) {
                throw new EOFException();
            }
            return rendered;
        }

        void close() {
            running.set(false);
            TabletAudio playback = audio;
            if (playback != null) playback.close();
            Thread outputWriter = writer;
            if (outputWriter != null) outputWriter.interrupt();
            Socket current = socket;
            if (current != null) {
                // SSLSocket.close() sends a TLS close_notify. Keep that network
                // write off the UI thread, including taps on Disconnect.
                new Thread(() -> {
                    try {
                        current.close();
                    } catch (IOException ignored) {
                        // Socket is already closing.
                    }
                }, "PadWireSocketClose").start();
            }
        }
    }

    private static final class H264Decoder {
        private static final String MIME_TYPE = MediaFormat.MIMETYPE_VIDEO_AVC;

        private final Surface surface;
        private final MediaCodec.BufferInfo bufferInfo = new MediaCodec.BufferInfo();
        private MediaCodec codec;
        private boolean awaitingKeyFrame = true;

        H264Decoder(Surface surface) {
            this.surface = surface;
        }

        boolean isConfigured() {
            return codec != null;
        }

        String configure(VideoConfiguration configuration) throws IOException {
            release();

            MediaFormat format = MediaFormat.createVideoFormat(
                    MIME_TYPE,
                    configuration.width,
                    configuration.height
            );
            format.setByteBuffer(
                    "csd-0",
                    withAnnexBStartCode(configuration.sequenceParameterSet)
            );
            format.setByteBuffer(
                    "csd-1",
                    withAnnexBStartCode(configuration.pictureParameterSet)
            );
            format.setInteger(
                    MediaFormat.KEY_FRAME_RATE,
                    configuration.framesPerSecond
            );
            format.setInteger(
                    MediaFormat.KEY_MAX_INPUT_SIZE,
                    MAX_PAYLOAD_BYTES
            );

            MediaCodecInfo decoderInfo = findCompatibleDecoder(configuration);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                format.setInteger(MediaFormat.KEY_PRIORITY, 0);
                format.setFloat(
                        MediaFormat.KEY_OPERATING_RATE,
                        configuration.framesPerSecond
                );
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
            }

            MediaCodec created = MediaCodec.createByCodecName(decoderInfo.getName());
            try {
                created.configure(format, surface, null, 0);
                created.start();
            } catch (RuntimeException error) {
                created.release();
                throw error;
            }
            codec = created;
            awaitingKeyFrame = true;
            return created.getName();
        }

        private static MediaCodecInfo findCompatibleDecoder(
                VideoConfiguration configuration
        ) throws IOException {
            android.media.MediaCodecList codecList = new android.media.MediaCodecList(
                    android.media.MediaCodecList.REGULAR_CODECS
            );
            for (MediaCodecInfo info : codecList.getCodecInfos()) {
                if (info.isEncoder()) {
                    continue;
                }
                for (String type : info.getSupportedTypes()) {
                    if (!MIME_TYPE.equalsIgnoreCase(type)) {
                        continue;
                    }
                    try {
                        MediaCodecInfo.VideoCapabilities videoCapabilities =
                                info.getCapabilitiesForType(type).getVideoCapabilities();
                        if (videoCapabilities != null
                                && videoCapabilities.areSizeAndRateSupported(
                                        configuration.width,
                                        configuration.height,
                                        configuration.framesPerSecond
                                )) {
                            return info;
                        }
                    } catch (IllegalArgumentException ignored) {
                        // Try the next AVC decoder advertised by the device.
                    }
                }
            }
            throw new IOException(
                    "This tablet has no H.264 decoder for "
                            + configuration.width + "×" + configuration.height
                            + " at " + configuration.framesPerSecond + " fps."
            );
        }

        DecodeResult queueFrame(
                byte[] frame,
                long presentationTimeMicroseconds,
                boolean keyFrame
        ) throws IOException {
            MediaCodec activeCodec = codec;
            if (activeCodec == null) {
                return new DecodeResult(false, 0);
            }

            int rendered = drainOutput(activeCodec, 0);
            if (awaitingKeyFrame && !keyFrame) {
                return new DecodeResult(false, rendered);
            }

            int inputIndex = activeCodec.dequeueInputBuffer(8_000);
            if (inputIndex < 0) {
                awaitingKeyFrame = true;
                return new DecodeResult(false, rendered);
            }

            ByteBuffer inputBuffer = activeCodec.getInputBuffer(inputIndex);
            if (inputBuffer == null || inputBuffer.capacity() < frame.length) {
                awaitingKeyFrame = true;
                return new DecodeResult(false, rendered);
            }

            inputBuffer.clear();
            inputBuffer.put(frame);
            activeCodec.queueInputBuffer(
                    inputIndex,
                    0,
                    frame.length,
                    presentationTimeMicroseconds,
                    0
            );
            if (keyFrame) {
                awaitingKeyFrame = false;
            }

            // Wait briefly for the first decoded output. ScreenCaptureKit may
            // send only one frame while the desktop is static; without this
            // wait that frame can remain queued until the screen changes.
            rendered += drainOutput(activeCodec, 8_000);
            return new DecodeResult(true, rendered);
        }

        int drainPendingOutput() {
            MediaCodec activeCodec = codec;
            return activeCodec == null ? 0 : drainOutput(activeCodec, 0);
        }

        private int drainOutput(MediaCodec activeCodec, long firstTimeoutUs) {
            int rendered = 0;
            boolean firstAttempt = true;
            while (true) {
                int outputIndex = activeCodec.dequeueOutputBuffer(
                        bufferInfo,
                        firstAttempt ? firstTimeoutUs : 0
                );
                firstAttempt = false;
                if (outputIndex >= 0) {
                    activeCodec.releaseOutputBuffer(outputIndex, true);
                    rendered++;
                } else if (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    // The Surface handles the new output format automatically.
                } else {
                    break;
                }
            }
            return rendered;
        }

        void release() {
            MediaCodec current = codec;
            codec = null;
            awaitingKeyFrame = true;
            if (current != null) {
                try {
                    current.stop();
                } catch (RuntimeException ignored) {
                    // The codec may already have stopped after a surface loss.
                }
                current.release();
            }
        }

        private static ByteBuffer withAnnexBStartCode(byte[] parameterSet) {
            byte[] data = new byte[4 + parameterSet.length];
            data[3] = 1;
            System.arraycopy(parameterSet, 0, data, 4, parameterSet.length);
            return ByteBuffer.wrap(data);
        }

        static final class DecodeResult {
            final boolean accepted;
            final int renderedFrames;

            DecodeResult(boolean accepted, int renderedFrames) {
                this.accepted = accepted;
                this.renderedFrames = renderedFrames;
            }
        }
    }

    private static final class VideoConfiguration {
        final int width;
        final int height;
        final int framesPerSecond;
        final byte[] sequenceParameterSet;
        final byte[] pictureParameterSet;

        VideoConfiguration(
                int width,
                int height,
                int framesPerSecond,
                byte[] sequenceParameterSet,
                byte[] pictureParameterSet
        ) {
            this.width = width;
            this.height = height;
            this.framesPerSecond = framesPerSecond;
            this.sequenceParameterSet = sequenceParameterSet;
            this.pictureParameterSet = pictureParameterSet;
        }

        static VideoConfiguration parse(byte[] payload) throws IOException {
            try (DataInputStream input = new DataInputStream(
                    new ByteArrayInputStream(payload)
            )) {
                int width = input.readUnsignedShort();
                int height = input.readUnsignedShort();
                int framesPerSecond = input.readUnsignedShort();
                int sequenceLength = input.readUnsignedShort();
                int pictureLength = input.readUnsignedShort();

                if (width == 0
                        || height == 0
                        || framesPerSecond == 0
                        || sequenceLength == 0
                        || pictureLength == 0
                        || sequenceLength + pictureLength != input.available()) {
                    throw new IOException("Invalid H.264 configuration.");
                }

                byte[] sequenceParameterSet = new byte[sequenceLength];
                byte[] pictureParameterSet = new byte[pictureLength];
                input.readFully(sequenceParameterSet);
                input.readFully(pictureParameterSet);

                return new VideoConfiguration(
                        width,
                        height,
                        framesPerSecond,
                        sequenceParameterSet,
                        pictureParameterSet
                );
            }
        }
    }

    private static final class Endpoint {
        final String host;
        final int port;
        final boolean wifi;
        final WifiLink.Pairing pairing;

        Endpoint(String host, int port) {
            this.host = host;
            this.port = port;
            this.wifi = false;
            this.pairing = null;
        }

        Endpoint(WifiLink.Pairing pairing) {
            this.host = pairing.host;
            this.port = WifiLink.VIDEO_PORT;
            this.wifi = true;
            this.pairing = pairing;
        }

    }
}
