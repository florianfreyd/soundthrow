#!/bin/bash
# Builds SoundThrow on this Mac and puts it in ~/Applications.
set -euo pipefail
say() { printf '%s\n' "$*"; }
[ "$(uname)" = Darwin ] || { say "SoundThrow needs a Mac."; exit 1; }
v=$(sw_vers -productVersion); major=${v%%.*}; rest=${v#*.}; minor=${rest%%.*}
if [ "$major" -lt 14 ] || { [ "$major" -eq 14 ] && [ "$minor" -lt 4 ]; }; then say "SoundThrow needs macOS 14.4 or newer. This Mac has $v."; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1; then
  say "Apple's free Command Line Tools are missing. Click Install in the window that opens, then run this again."
  xcode-select --install || true; exit 1
fi
here="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd)"
if [ ! -f "$here/Stream.swift" ]; then
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  curl -fsSL https://github.com/florianfreyd/soundthrow/archive/refs/heads/main.tar.gz | tar xz -C "$tmp" --strip-components 1
  here="$tmp"
fi
say "Building, about a minute..."
"$here/build.sh"
pkill -x SoundThrow 2>/dev/null && sleep 2 || true
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/SoundThrow.app"
cp -R "$here/build/SoundThrow.app" "$HOME/Applications/"
open "$HOME/Applications/SoundThrow.app"
say "Done. Look for the speaker icon in the menu bar."
