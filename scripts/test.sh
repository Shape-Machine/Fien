#!/bin/bash
# Run all FienKit unit tests.
set -euo pipefail
cd "$(dirname "$0")/../Packages/FienKit"
swift test "$@"
