# PadWire

PadWire turns a Xiaomi Pad 7 Pro into a second display for an Apple Silicon Mac over USB or local Wi-Fi. The Mac creates a virtual display, captures it with ScreenCaptureKit, encodes H.264 with VideoToolbox, and streams it to the tablet's MediaCodec decoder. PadWire 0.5.0 also supports tablet touch and mirrored Mac audio.

This project adapts [DeskWeave](https://github.com/TTiba/deskwave) by Raphael Correa and contributors under the [MIT license](LICENSE). It uses a private macOS virtual-display API, so a macOS update may break it and Mac App Store distribution is not suitable.

## Everyday use

1. Open `PadWire.app`. Its icon appears in the Mac menu bar.
2. Connect the unlocked tablet with a data-capable USB cable. The first time, enable **Developer options → USB debugging** on the tablet and approve the Mac.
3. If the tablet app is missing or outdated, choose **Install PadWire on Tablet…** in the Mac menu.
4. Allow **Screen Recording** for PadWire when macOS asks. Restart PadWire if macOS requires it.

For Wi-Fi, choose **Pair Tablet over Wi-Fi…** in the Mac menu. Open PadWire on the tablet, tap **Pair over Wi-Fi…**, select the Mac discovered on the local network, and enter the eight-digit code shown on the Mac. The code lasts two minutes and can pair one tablet. If discovery does not show the Mac, enter its local address and full identity from the Mac pairing window. After pairing, open PadWire on the tablet to reconnect automatically while both devices are on the same reachable local network. A USB cable with authorized debugging takes priority whenever it is attached. Use **Forget Wi-Fi Pairing** on the Mac or **Wi-Fi pairing options… → Forget pairing** on the tablet to remove the saved connection.

PadWire then creates the display, prepares USB forwarding, opens the tablet app, and starts the stream. Drag a Mac window onto the new display. Use **Open Display Settings…** in the menu to arrange it. The **Refresh Rate** menu requests 120 fps by default and offers 60 fps. If the Mac or tablet cannot start at 120 fps, PadWire falls back to 60 fps. The menu shows the requested and active display rates, plus live capture and encode rates. It also offers Disconnect, Reconnect, Settings, and an opt-in Launch at Login control.

**Tablet Touch** is enabled from the Mac menu. Select **Allow Touch Control…** and grant macOS Accessibility permission when prompted. Tap to click, drag to move or select, tap with two fingers for a context menu, and swipe with two fingers to scroll. The small control at the tablet's top left opens PadWire's connection and audio controls. A stylus sends hover, pressure, tilt, and side-button information when Android reports it; Mac apps vary in whether they use those fields. Pinch maps to zoom in Safari and Preview, rotation maps to 90-degree turns in Preview, and three-finger horizontal swipes map to Safari history navigation. These are application shortcuts, not native trackpad gestures.

**Send Audio to Tablet** mirrors Mac system audio while Mac speakers continue playing. Toggle it from the Mac menu, or mute only the tablet using its control overlay. PadWire does not capture the tablet or Mac microphone.

The Mac app includes its own ADB executable and tablet APK; users do not need to install Platform Tools or run a connection script. PadWire switches back to Wi-Fi after USB disconnects when the tablet has been paired. After 30 seconds without either transport, it removes the virtual display.

## Build

Requirements: macOS 15 or newer, Xcode Command Line Tools, Java 17, Android SDK 36, Android NDK 28 or newer, and Android SDK Platform Tools. The installed Android app needs Android 8 or newer, an arm64 CPU, and a hardware H.264 decoder.

The Mac and tablet include the same pinned [BoringSSL](https://github.com/google/boringssl) SPAKE2 implementation. Run `ANDROID_HOME=/path/to/sdk scripts/build-crypto.sh` when changing the native library; the script checks out commit `28b35f3b3e55ea27a855a513bfe68bace2d56d66` and rebuilds the Mac and Android arm64 artifacts. The bundled binaries and BoringSSL license are in `macOS/DeskWeaveMac/Native` and `android/DeskWeaveAndroid/app/src/main/jniLibs/arm64-v8a`.

Build the tablet app first from `android/DeskWeaveAndroid` with `./gradlew assembleDebug`, then copy its APK to `release/PadWire-0.5.0-debug.apk`. Use the same signing key as an earlier installation so Android accepts an in-place update.

Build the Mac bundle with:

```sh
PADWIRE_ADB_PATH=/path/to/platform-tools/adb macOS/DeskWeaveMac/build-app.sh
```

The bundle is written to `macOS/DeskWeaveMac/dist/PadWire.app`. `PADWIRE_APK_PATH` can override the default APK path. Icon sources are in `assets/`; `scripts/generate-icons.sh` regenerates the Mac icon resources.

## Current limits

USB still requires the one-time debugging approval. USB video listens only on `127.0.0.1:5901`; ADB reverse forwards the tablet's loopback port to it. The Mac passes a fresh token through ADB and verifies a challenge response before streaming or accepting input. Wi-Fi pairing uses TCP port 5902 and authenticated TLS streaming uses TCP port 5903. The short code is used only in SPAKE2 and never transmitted directly. Pairing delivers a random tablet credential and a pin for the Mac's TLS public key, stored with Android Keystore and Mac Keychain. A fresh credential challenge is required before streaming starts. Genuine system-wide multitouch and guaranteed pen digitizer behavior require Apple's virtual HID entitlement, which this ad-hoc signed build does not have. The current build is tuned for the Xiaomi Pad 7 Pro. On the tested Mac, macOS reports the virtual display at 120 Hz but both ScreenCaptureKit and the legacy Core Graphics capture stream supplied about 60 frames per second during a 120 redraw test. Selecting 120 Hz is therefore a request, not a guarantee of 120 delivered frames per second.
