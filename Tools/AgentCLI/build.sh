#!/bin/zsh
# Builds vjdeckctl. It is separate from the app: nothing in VJDeck.xcodeproj uses it.
#
#   Tools/AgentCLI/build.sh [output]    (default .build/vjdeckctl)
set -euo pipefail
HERE=${0:A:h}
OUT=${1:-$HERE/../../.build/vjdeckctl}
mkdir -p "${OUT:h}"
xcrun swiftc -O -swift-version 5 "$HERE/main.swift" -o "$OUT"
print -r -- "${OUT:A}"
