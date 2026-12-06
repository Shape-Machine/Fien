#!/bin/bash
# Build Fien.app (Debug by default). Usage: scripts/build.sh [Debug|Release]
#
# Signing: ad-hoc unless FIEN_TEAM_ID is set, in which case the build is signed with the team's
# "Developer ID Application" certificate (override with FIEN_SIGN_IDENTITY). Notarized releases:
# use scripts/release.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-Debug}"

SIGN_ARGS=()
if [[ -n "${FIEN_TEAM_ID:-}" ]]; then
  SIGN_ARGS=(
    CODE_SIGN_STYLE=Manual
    DEVELOPMENT_TEAM="$FIEN_TEAM_ID"
    CODE_SIGN_IDENTITY="${FIEN_SIGN_IDENTITY:-Developer ID Application}"
    OTHER_CODE_SIGN_FLAGS=--timestamp
  )
fi

xcodegen generate --quiet

LOG="build/xcodebuild-$CONFIG.log"
mkdir -p build
# Full log goes to $LOG; only errors and the result line are shown. With pipefail the script
# fails when xcodebuild fails (grep finding nothing is not an error, hence the `|| [[ $? == 1 ]]`).
xcodebuild -project Fien.xcodeproj -scheme Fien -configuration "$CONFIG" \
  -derivedDataPath build/DerivedData -destination "platform=macOS,arch=arm64" \
  -skipPackagePluginValidation -skipMacroValidation ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} build -quiet 2>&1 \
  | tee "$LOG" | { grep -E "error|warning: unre|BUILD" || [[ $? == 1 ]]; }

APP="build/DerivedData/Build/Products/$CONFIG/Fien.app"
test -d "$APP" || { echo "error: $APP was not produced (see $LOG)" >&2; exit 1; }
echo "Built: $APP"
