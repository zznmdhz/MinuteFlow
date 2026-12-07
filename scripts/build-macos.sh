#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Fail before version checks or compilation; never fall back to ad-hoc signing.
python3 scripts/macos-signing.py preflight

release_version=$(python3 -c 'import json; print(json.load(open("version.json"))["version"])')
release_build=$(python3 -c 'import json; print(json.load(open("version.json"))["build"])')

mkdir -p artifacts/macos .build/release-direct
sources=()
while IFS= read -r -d '' path; do sources+=("$path"); done < <(find MinuteFlow -name '*.swift' -print0)

# Apple Silicon (arm64) only, size-optimized + dead-strip + symbol strip (< 3.5 MB app bundle)
swiftc -Osize -whole-module-optimization -swift-version 6 -parse-as-library \
  -target arm64-apple-macos14.0 "${sources[@]}" \
  -o .build/release-direct/MinuteFlow-arm64 \
  -Xlinker -dead_strip \
  -framework SwiftUI -framework AppKit -framework AVFoundation \
  -framework CoreAudio -framework ScreenCaptureKit -framework Security \
  -framework CryptoKit -lsqlite3

strip -x .build/release-direct/MinuteFlow-arm64

build_stage=$(mktemp -d "$PWD/.build/MinuteFlow-macos-build-XXXXXX")
bundle="$build_stage/MinuteFlow.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp .build/release-direct/MinuteFlow-arm64 "$bundle/Contents/MacOS/MinuteFlow"
cp MinuteFlow/Resources/AppIcon.icns "$bundle/Contents/Resources/AppIcon.icns"
cp MinuteFlow/Supporting/Info.plist "$bundle/Contents/Info.plist"
plist="$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable MinuteFlow' "$plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.minuteflow.app' "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $release_version" "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $release_build" "$plist"
/usr/libexec/PlistBuddy -c 'Set :LSMinimumSystemVersion 14.0' "$plist"
xattr -cr "$bundle"
python3 scripts/macos-signing.py sign "$bundle"
ditto -c -k --sequesterRsrc --keepParent "$bundle" "artifacts/MinuteFlow-v$release_version-macOS-arm64.zip"
printf 'MACOS_STAGED_APP=%s\n' "$bundle"
