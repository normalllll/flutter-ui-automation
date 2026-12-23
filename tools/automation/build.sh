#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
platform="${1:-}"
case "$platform" in linux|macos|ios) ;; *) echo 'Usage: build.sh linux|macos|ios' >&2; exit 2 ;; esac
# Use the same SDK the MCP is later given with --flutter-root, like build.ps1.
if [[ -n "${FLUTTER_ROOT:-}" ]]; then
  export PATH="$FLUTTER_ROOT/bin:$PATH"
fi
cd "$root/tools/automation"
dart pub get
mkdir -p build
# Lets the service report that its sources have changed since this build.
fingerprint="$(dart run bin/fingerprint.dart | tail -n 1)"
[[ "$fingerprint" =~ ^[0-9a-f]{64}$ ]] || { echo 'Source fingerprint failed' >&2; exit 1; }
dart compile exe "--define=SOURCE_FINGERPRINT=$fingerprint" bin/automation.dart -o build/automation
if [[ "$platform" == linux ]]; then
  # Staged and published, as the service does: it accepts only published output.
  staging="$root/tools/linux_capture/build/staging"
  published="$root/tools/linux_capture/build/published"
  cmake -S "$root/tools/linux_capture" -B "$staging"
  cmake --build "$staging" --clean-first
  mkdir -p "$published"
  cp "$staging/capture" "$published/capture.partial"
  mv -f "$published/capture.partial" "$published/capture"
elif [[ "$platform" == macos ]]; then
  # Staged and published, as the service does: it accepts only published output.
  bundle="$root/tools/macos_capture/build/staging/FlutterUICapture.app"
  published="$root/tools/macos_capture/build/published"
  rm -rf "$bundle"
  mkdir -p "$bundle/Contents/MacOS"
  cp "$root/tools/macos_capture/Info.plist" "$bundle/Contents/Info.plist"
  xcrun swiftc -parse-as-library "$root/tools/macos_capture/main.swift" -o "$bundle/Contents/MacOS/capture"
  codesign --force --sign - --identifier io.github.normalllll.flutter-ui-automation.capture "$bundle"
  mkdir -p "$published"
  rm -rf "$published/FlutterUICapture.app"
  mv "$bundle" "$published/FlutterUICapture.app"
fi
cd "$root/examples/capture_lab"
flutter pub get
if [[ "$platform" == ios ]]; then
  flutter build ios --simulator --debug -t lib/platform_driver_main.dart
else
  flutter build "$platform" --debug -t lib/platform_driver_main.dart
fi
