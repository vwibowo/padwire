#!/bin/sh
set -eu

if ! command -v adb >/dev/null 2>&1; then
  echo "adb is required. Install Android SDK Platform Tools, then put adb on PATH." >&2
  exit 1
fi

device_count=$(adb devices | awk 'NR > 1 && $2 == "device" { count++ } END { print count+0 }')
if [ "$device_count" -ne 1 ]; then
  echo "Connect exactly one unlocked Android tablet with USB debugging enabled." >&2
  echo "Approve the USB debugging prompt, then check: adb devices" >&2
  exit 1
fi

adb reverse tcp:5901 tcp:5901
echo "USB forwarding is ready. Start the Mac display, then tap Connect on the tablet."
echo "To remove forwarding later: adb reverse --remove tcp:5901"
