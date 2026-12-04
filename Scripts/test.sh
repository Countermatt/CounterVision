#!/bin/zsh
# Runs the test suite with Command Line Tools only (no Xcode).
# Workaround: the default build doesn't always pass the Swift Testing macro plugin to the compiler
# ("plugin for module 'TestingMacros' not found"), so we pass its path explicitly.
# Usage: Scripts/test.sh [--filter VisAudioTests] [--scratch-path .build-xyz]  (extra args go to `swift test`)
set -euo pipefail
cd "$(dirname "$0")/.."
PLUGINS=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
SCRATCH=.build
args=("$@")
for ((i=1; i<=${#args}; i++)); do [[ "${args[i]}" == "--scratch-path" ]] && SCRATCH="${args[i+1]}"; done
swift build --build-tests --scratch-path "$SCRATCH" -Xswiftc -plugin-path -Xswiftc "$PLUGINS"
swift test --skip-build "$@"
