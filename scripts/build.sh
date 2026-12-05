#!/bin/bash
# Build Fien.app (Debug by default). Usage: scripts/build.sh [Debug|Release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-Debug}"
xcodegen generate --quiet
xcodebuild -project Fien.xcodeproj -scheme Fien -configuration "$CONFIG" \
  -derivedDataPath build/DerivedData -destination "platform=macOS,arch=arm64" -skipPackagePluginValidation -skipMacroValidation build -quiet 2>&1 | grep -E "error|warning: unre|BUILD" || true
test -d "build/DerivedData/Build/Products/$CONFIG/Fien.app" && echo "Built: build/DerivedData/Build/Products/$CONFIG/Fien.app"
