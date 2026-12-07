#!/bin/bash
# Offline self-tests: audio DSP on synthetic sound, screen analysis on synthetic frames,
# HD-rumble encoding, patterns, mod-event parsing, sound classifier.
set -e
cd "$(dirname "$0")/Sources/HapticBuddy"
OUT=$(mktemp -d)
SRC="Prefs.swift AudioReactor.swift EventDetector.swift Haptics.swift RumbleOutput.swift ProControllerHID.swift EventServer.swift ScreenAnalyzer.swift InputHaptics.swift FluxDetector.swift"
mkdir -p "$OUT/a" "$OUT/b"
cp ../../Tools/selftest.swift "$OUT/a/main.swift"
cp ../../Tools/screentest.swift "$OUT/b/main.swift"
swiftc -O -o "$OUT/selftest" "$OUT/a/main.swift" $SRC
swiftc -O -o "$OUT/screentest" "$OUT/b/main.swift" ScreenAnalyzer.swift
echo "== audio / output / events"; "$OUT/selftest"
echo "== screen"; "$OUT/screentest"
