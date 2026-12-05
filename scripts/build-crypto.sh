#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
REVISION=28b35f3b3e55ea27a855a513bfe68bace2d56d66
WORK="${PADWIRE_CRYPTO_WORK:-${TMPDIR:-/tmp}/padwire-crypto-build}"
SOURCE="${PADWIRE_BORINGSSL_SOURCE:-$WORK/boringssl}"
ANDROID_SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$ANDROID_SDK" ]]; then
    echo "Set ANDROID_HOME to an Android SDK with NDK 28 or newer." >&2
    exit 1
fi
if [[ ! -d "$SOURCE/.git" ]]; then
    git clone https://github.com/google/boringssl.git "$SOURCE"
fi
ACTUAL=$(git -C "$SOURCE" rev-parse HEAD)
if [[ "$ACTUAL" != "$REVISION" ]]; then
    git -C "$SOURCE" checkout "$REVISION"
fi

MAC_BUILD="$WORK/mac"
cmake -S "$SOURCE" -B "$MAC_BUILD" \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0
cmake --build "$MAC_BUILD" --target crypto -j 6
mkdir -p "$ROOT/macOS/DeskWeaveMac/Native/include"
cp "$MAC_BUILD/libcrypto.a" "$ROOT/macOS/DeskWeaveMac/Native/libcrypto.a"
cp -R "$SOURCE/include/openssl" "$ROOT/macOS/DeskWeaveMac/Native/include/"
cp "$SOURCE/LICENSE" "$ROOT/macOS/DeskWeaveMac/Native/BORINGSSL-LICENSE.txt"
mkdir -p "$ROOT/android/DeskWeaveAndroid/app/src/main/assets"
cp "$SOURCE/LICENSE" \
    "$ROOT/android/DeskWeaveAndroid/app/src/main/assets/BORINGSSL-LICENSE.txt"

NDK=$(find "$ANDROID_SDK/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -1)
if [[ -z "$NDK" ]]; then
    echo "Install an Android NDK before building the native receiver." >&2
    exit 1
fi
ANDROID_BUILD="$WORK/android-arm64"
cmake -S "$SOURCE" -B "$ANDROID_BUILD" \
    -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=26 \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF
cmake --build "$ANDROID_BUILD" --target crypto -j 6

TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/darwin-x86_64/bin"
CC="$TOOLCHAIN/aarch64-linux-android26-clang"
CXX="$TOOLCHAIN/aarch64-linux-android26-clang++"
COMMON=( -O2 -fPIC -I "$SOURCE/include" \
    -I "$ROOT/macOS/DeskWeaveMac/Sources/PadWireCrypto/include" )
"$CC" "${COMMON[@]}" -c \
    "$ROOT/macOS/DeskWeaveMac/Sources/PadWireCrypto/PadWireCrypto.c" \
    -o "$ANDROID_BUILD/PadWireCrypto.o"
"$CC" "${COMMON[@]}" -I "$NDK/toolchains/llvm/prebuilt/darwin-x86_64/sysroot/usr/include" \
    -c "$ROOT/android/DeskWeaveAndroid/app/src/main/cpp/PadWireJNI.c" \
    -o "$ANDROID_BUILD/PadWireJNI.o"
DEST="$ROOT/android/DeskWeaveAndroid/app/src/main/jniLibs/arm64-v8a"
mkdir -p "$DEST"
"$CXX" -shared "$ANDROID_BUILD/PadWireCrypto.o" "$ANDROID_BUILD/PadWireJNI.o" \
    "$ANDROID_BUILD/libcrypto.a" -static-libstdc++ -o "$DEST/libpadwirecrypto.so"
echo "Updated Mac BoringSSL library and Android arm64 JNI library."
