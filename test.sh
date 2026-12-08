#!/bin/sh
# Runs the Swift tests. Without Xcode (Command Line Tools only), SwiftPM does not find the
# Testing framework by itself: pass its path here rather than in Package.swift, so apps that
# depend on the package are not affected.
set -e
cd "$(dirname "$0")"
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
L=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
if xcode-select -p 2>/dev/null | grep -q CommandLineTools && [ -d "$F/Testing.framework" ]; then
  exec swift test -Xswiftc -F -Xswiftc "$F" -Xlinker -F -Xlinker "$F" \
    -Xlinker -rpath -Xlinker "$F" -Xlinker -rpath -Xlinker "$L" "$@"
fi
exec swift test "$@"
