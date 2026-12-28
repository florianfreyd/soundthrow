#!/bin/bash
# Builds SoundThrow.app into build/. SIGN_ID="Apple Development" keeps the macOS permissions between rebuilds.
set -euo pipefail
cd "$(dirname "$0")"
A=build/SoundThrow.app
rm -rf "$A"; mkdir -p "$A/Contents/MacOS"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.4" Core.swift Stream.swift main.swift -o "$A/Contents/MacOS/SoundThrow"
cp Info.plist "$A/Contents/Info.plist"
codesign --force --sign "${SIGN_ID:--}" "$A"
echo "built $A"
