#!/bin/bash
pkill -x SoundThrow 2>/dev/null && sleep 2
rm -rf "$HOME/Applications/SoundThrow.app" "$HOME/Library/Logs/SoundThrow.log"
defaults delete io.github.florianfreyd.soundthrow 2>/dev/null
tccutil reset All io.github.florianfreyd.soundthrow >/dev/null 2>&1
echo "SoundThrow is gone."
