#!/bin/bash
# Build and launch Fien (Debug).
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build.sh "${1:-Debug}"
open "build/DerivedData/Build/Products/${1:-Debug}/Fien.app"
