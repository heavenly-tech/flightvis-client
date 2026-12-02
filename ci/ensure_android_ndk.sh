#!/usr/bin/env bash
# Ensure pinned NDK (android/app/build.gradle.kts) before Gradle — mirrors .github/actions/setup-android-ndk.
set -euo pipefail

NDK_VERSION="${FLIGHTVIS_NDK_VERSION:-28.2.13676358}"
SDK="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-/opt/android-sdk-linux}}"
export ANDROID_SDK_ROOT="$SDK"
export ANDROID_HOME="$SDK"
NDK_DIR="$SDK/ndk/$NDK_VERSION"

if [ -f "$NDK_DIR/source.properties" ]; then
  echo "flightvis-ci: NDK $NDK_VERSION at $NDK_DIR"
  exit 0
fi

SDKMANAGER="$SDK/cmdline-tools/latest/bin/sdkmanager"
if [ ! -x "$SDKMANAGER" ]; then
  SDKMANAGER="$(find "$SDK/cmdline-tools" -name sdkmanager -type f 2>/dev/null | head -1 || true)"
fi
if [ -z "$SDKMANAGER" ] || [ ! -x "$SDKMANAGER" ]; then
  echo "sdkmanager not found under $SDK"
  exit 1
fi

yes | "$SDKMANAGER" --licenses >/dev/null 2>&1 || true

install_pkg() {
  local pkg="$1"
  echo "flightvis-ci: sdkmanager install $pkg"
  "$SDKMANAGER" --install "$pkg" || echo "flightvis-ci: warning: optional package $pkg failed"
}

for attempt in 1 2 3; do
  if [ -f "$NDK_DIR/source.properties" ]; then
    echo "flightvis-ci: NDK $NDK_VERSION at $NDK_DIR"
    exit 0
  fi
  echo "flightvis-ci: NDK install attempt $attempt/3"
  install_pkg "ndk;$NDK_VERSION"
  # platforms;android-37 is not in current sdkmanager feeds; API 37 uses platforms;android-37.0.
  install_pkg "platforms;android-36"
  install_pkg "platforms;android-37.0"
  install_pkg "build-tools;36.0.0"
  if [ -f "$NDK_DIR/source.properties" ]; then
    exit 0
  fi
  if [ "$attempt" -lt 3 ]; then
    sleep $((attempt * 20))
  fi
done

echo "NDK $NDK_VERSION install failed (missing $NDK_DIR/source.properties)"
exit 1