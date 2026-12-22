#!/bin/sh
# PROTOTYPE (throwaway) — one command to run the Phase 0 spike.
set -e
cd "$(dirname "$0")"
swiftc -I . -Xcc -I/opt/homebrew/include -L /opt/homebrew/lib probe.swift -o probe \
    -Xlinker -rpath -Xlinker /opt/homebrew/lib
./probe
