#!/bin/sh
# Gated real-device tests (ADR-4): requires the iPhone plugged in, trusted, unlocked.
# Usage: scripts/run-integration.sh            # all device tests
#        scripts/run-integration.sh <pattern>  # filtered
set -e
cd "$(dirname "$0")/../Packages/IDeviceCore"
ISHARE_INTEGRATION=1 swift test --filter "DeviceIntegrationTests${1:+ and $1}"
