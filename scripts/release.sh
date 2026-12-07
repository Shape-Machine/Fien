#!/bin/bash
# Build, sign (Developer ID + hardened runtime), notarize, staple and verify a Fien release.
#
# Required environment:
#   FIEN_TEAM_ID          Apple Developer Team ID (10 characters) owning the Developer ID certificate.
#   FIEN_NOTARY_PROFILE   notarytool keychain profile name, created once with:
#                           xcrun notarytool store-credentials <profile> --apple-id <id> --team-id <team>
# Optional:
#   FIEN_SIGN_IDENTITY    codesign identity (SHA-1 or full name). Default: the keychain's
#                         "Developer ID Application: … (FIEN_TEAM_ID)" certificate.
#   FIEN_SKIP_NOTARIZE=1  Sign and package only (no notarization/stapling; Gatekeeper checks are skipped).
#   FIEN_ADHOC=1          No Developer ID needed: ad-hoc signed, not notarized. For local testing only;
#                         Gatekeeper blocks it on other Macs until it's opened with right-click ▸ Open.
#
# Output: build/release/Fien-<version>.dmg and build/release/Fien-<version>.zip (both notarized/stapled).
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "error: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

ADHOC="${FIEN_ADHOC:-0}"
if [[ "$ADHOC" == 1 ]]; then
  FIEN_SKIP_NOTARIZE=1
else
  : "${FIEN_TEAM_ID:?set FIEN_TEAM_ID to your Apple Developer Team ID, or FIEN_ADHOC=1 for a local build}"
  [[ "$FIEN_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || die "FIEN_TEAM_ID doesn't look like a Team ID"
fi
if [[ "${FIEN_SKIP_NOTARIZE:-0}" != 1 ]]; then
  : "${FIEN_NOTARY_PROFILE:?set FIEN_NOTARY_PROFILE to a notarytool keychain profile (see header)}"
fi
for tool in xcodegen xcodebuild codesign hdiutil ditto plutil; do
  command -v "$tool" >/dev/null || die "$tool not found"
done

# Resolve the signing identity to a certificate SHA-1 so codesign never picks an ambiguous match.
if [[ "$ADHOC" == 1 ]]; then
  IDENTITY="-"
elif [[ -n "${FIEN_SIGN_IDENTITY:-}" ]]; then
  IDENTITY="$FIEN_SIGN_IDENTITY"
else
  IDENTITY="$(security find-identity -v -p codesigning \
    | awk -v team="($FIEN_TEAM_ID)" '/"Developer ID Application: / && index($0, team) { print $2; exit }')"
  [[ -n "$IDENTITY" ]] || die "no valid 'Developer ID Application' certificate for team $FIEN_TEAM_ID in the keychain"
fi

DERIVED="build/release/DerivedData"
OUT="build/release"
rm -rf "$OUT"
mkdir -p "$OUT"

step "Generating project"
xcodegen generate --quiet

step "Building Release"
LOG="$OUT/xcodebuild.log"
if [[ "$ADHOC" == 1 ]]; then
  SIGN_SETTINGS=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- ENABLE_HARDENED_RUNTIME=YES)
  TIMESTAMP=()
else
  SIGN_SETTINGS=(CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$FIEN_TEAM_ID" CODE_SIGN_IDENTITY="$IDENTITY"
                 ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp)
  TIMESTAMP=(--timestamp)
fi
xcodebuild -project Fien.xcodeproj -scheme Fien -configuration Release \
  -derivedDataPath "$DERIVED" -destination "generic/platform=macOS" \
  -skipPackagePluginValidation -skipMacroValidation "${SIGN_SETTINGS[@]}" \
  clean build >"$LOG" 2>&1 || { tail -50 "$LOG" >&2; die "xcodebuild failed (full log: $LOG)"; }

BUILT="$DERIVED/Build/Products/Release/Fien.app"
[[ -d "$BUILT" ]] || die "$BUILT not found"
APP="$OUT/Fien.app"
ditto "$BUILT" "$APP"

VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
BUILD="$(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist")"
[[ "$VERSION" != *'$('* ]] || die "Info.plist version was not expanded: $VERSION"
NAME="Fien-$VERSION"
echo "Version $VERSION ($BUILD)"

step "Signing (inside-out)"
# Every Mach-O in the bundle other than the main executable (the `fien` CLI in
# SharedSupport/bin, plus anything embedded later) is signed first, then the app itself.
SIGN=(codesign --force ${TIMESTAMP[@]+"${TIMESTAMP[@]}"} --options runtime --sign "$IDENTITY")
while IFS= read -r -d '' f; do
  [[ "$f" == "$APP/Contents/MacOS/Fien" ]] && continue
  if file -b "$f" | grep -q 'Mach-O'; then
    echo "  $f"
    "${SIGN[@]}" "$f"
  fi
done < <(find "$APP/Contents" -type f -perm -u+x -print0)
# Nested bundles with code (frameworks, plug-ins, XPC services, helper apps), deepest first.
while IFS= read -r -d '' b; do
  echo "  $b"
  "${SIGN[@]}" "$b"
done < <(find "$APP/Contents" -depth -type d \( -name '*.framework' -o -name '*.appex' -o -name '*.xpc' -o -name '*.app' -o -name '*.bundle' \) \
  -exec sh -c 'test -d "$1/Contents/MacOS"' _ {} \; -print0)
"${SIGN[@]}" "$APP"

step "Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP"
INFO="$(codesign -dv --verbose=2 "$APP" 2>&1)"
grep -E '^(Authority|TeamIdentifier|Timestamp|Runtime Version|CodeDirectory)' <<<"$INFO" || true
grep -q 'flags=.*runtime' <<<"$INFO" || die "hardened runtime flag missing on the app"
if [[ "$ADHOC" != 1 ]]; then
  grep -q "^TeamIdentifier=$FIEN_TEAM_ID\$" <<<"$INFO" || die "app is not signed by team $FIEN_TEAM_ID"
  grep -q '^Timestamp=' <<<"$INFO" || die "app signature has no secure timestamp"
fi
ENTS="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null || true)"
if grep -q 'get-task-allow' <<<"$ENTS"; then
  die "app has the get-task-allow entitlement (debug build?); notarization would reject it"
fi
CLI="$APP/Contents/SharedSupport/bin/fien"
if [[ -f "$CLI" ]]; then
  codesign --verify --strict --verbose=2 "$CLI"
  CLI_INFO="$(codesign -dv --verbose=2 "$CLI" 2>&1)"
  grep -q 'flags=.*runtime' <<<"$CLI_INFO" || die "hardened runtime flag missing on $CLI"
  [[ "$ADHOC" == 1 ]] || grep -q '^Timestamp=' <<<"$CLI_INFO" || die "$CLI has no secure timestamp"
fi

step "Creating disk image"
STAGE="$OUT/dmg-staging"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Fien.app"
ln -s /Applications "$STAGE/Applications"
DMG="$OUT/$NAME.dmg"
hdiutil create -volname "Fien $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$STAGE"
codesign --force ${TIMESTAMP[@]+"${TIMESTAMP[@]}"} --sign "$IDENTITY" "$DMG"
codesign --verify --strict --verbose=2 "$DMG"

ZIP="$OUT/$NAME.zip"
if [[ "${FIEN_SKIP_NOTARIZE:-0}" == 1 ]]; then
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  step "Skipping notarization (FIEN_SKIP_NOTARIZE=1)"
  [[ "$ADHOC" == 1 ]] && echo "Ad-hoc signed, not notarized:" || echo "Signed, not notarized:"
  echo "  $DMG"
  echo "  $ZIP"
  shasum -a 256 "$DMG" "$ZIP"
  exit 0
fi

step "Notarizing $DMG (this can take a few minutes)"
RESULT="$OUT/notary-result.json"
xcrun notarytool submit "$DMG" --keychain-profile "$FIEN_NOTARY_PROFILE" --wait --output-format json >"$RESULT" \
  || { cat "$RESULT" >&2 || true; die "notarytool submit failed"; }
STATUS="$(plutil -extract status raw "$RESULT" 2>/dev/null || echo unknown)"
SUBMISSION="$(plutil -extract id raw "$RESULT" 2>/dev/null || echo "")"
if [[ "$STATUS" != "Accepted" ]]; then
  [[ -n "$SUBMISSION" ]] && xcrun notarytool log "$SUBMISSION" --keychain-profile "$FIEN_NOTARY_PROFILE" "$OUT/notary-log.json" || true
  die "notarization status: $STATUS (log: $OUT/notary-log.json)"
fi
echo "Accepted (submission $SUBMISSION)"

step "Stapling"
# The DMG submission covers the app inside it, so both get a ticket.
xcrun stapler staple "$DMG"
xcrun stapler staple "$APP"
xcrun stapler validate "$DMG"
xcrun stapler validate "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

step "Gatekeeper assessment"
codesign --verify --deep --strict --verbose=2 "$APP"
spctl -a -vv -t exec "$APP"
spctl -a -vv -t open --context context:primary-signature "$DMG"

step "Done"
echo "  $DMG"
echo "  $ZIP"
shasum -a 256 "$DMG" "$ZIP"
