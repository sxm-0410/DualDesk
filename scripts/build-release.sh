#!/usr/bin/env bash
# Builds a signed Release DualDesk.app and dist/DualDesk-<version>.dmg.
#
#   scripts/build-release.sh
#
# Steps: xcodegen generate -> clean Release build (signed, -allowProvisioningUpdates) into a fixed
# derived-data path -> check version/icon in Info.plist -> codesign --verify -> copy the app to dist/
# -> create-dmg (volume "DualDesk", app + Applications link) -> mount read-only and check -> SHA-256.
#
# Idempotent (re-running replaces dist/DualDesk.app and the DMG), fails on the first error, no sudo.
# Needs: Xcode, xcodegen, create-dmg (brew install xcodegen create-dmg).
#
# Environment:
#   DERIVED_DATA=/tmp/dd-release   derived-data path of the build
#   DMG_FINDER_LAYOUT=1            also let create-dmg arrange the window through Finder (AppleScript;
#                                  macOS asks once to let your terminal control Finder). Default off:
#                                  the DMG still holds DualDesk.app and an Applications link.
#
# Not done here (needs a paid Apple Developer membership): Developer ID signing and notarization.
# See "Release" in mac/README.md for that stage.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAC_DIR="$REPO_ROOT/mac"
DIST_DIR="$REPO_ROOT/dist"
DERIVED_DATA="${DERIVED_DATA:-/tmp/dd-release}"
APP_NAME="DualDesk"
EXPECTED_TEAM="LFFCQHYW9K"

step() { printf '\n==> %s\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

for tool in xcodegen xcodebuild create-dmg codesign hdiutil shasum ditto; do
  command -v "$tool" >/dev/null || fail "$tool not found (brew install xcodegen create-dmg; Xcode for the rest)"
done
[[ $EUID -ne 0 ]] || fail "do not run as root"

# Single source of the version: mac/project.yml (settings.base).
read_setting() {
  sed -nE "s/^[[:space:]]+$1:[[:space:]]*\"?([^\"]+)\"?[[:space:]]*$/\1/p" "$MAC_DIR/project.yml" | head -1
}
VERSION="$(read_setting MARKETING_VERSION)"
BUILD="$(read_setting CURRENT_PROJECT_VERSION)"
[[ -n "$VERSION" && -n "$BUILD" ]] || fail "MARKETING_VERSION / CURRENT_PROJECT_VERSION missing in mac/project.yml"
echo "DualDesk $VERSION ($BUILD)"

step "xcodegen generate"
(cd "$MAC_DIR" && xcodegen generate --quiet)

step "Release build -> $DERIVED_DATA"
LOG="$DERIVED_DATA-build.log"
mkdir -p "$(dirname "$LOG")"
if ! (cd "$MAC_DIR" && xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -configuration Release \
      -destination 'platform=macOS' -derivedDataPath "$DERIVED_DATA" -allowProvisioningUpdates \
      clean build) >"$LOG" 2>&1; then
  grep -E "error:|BUILD FAILED" "$LOG" | tail -20 >&2 || true
  fail "xcodebuild failed (full log: $LOG)"
fi
echo "build succeeded (log: $LOG)"

BUILT_APP="$DERIVED_DATA/Build/Products/Release/$APP_NAME.app"
[[ -d "$BUILT_APP" ]] || fail "$BUILT_APP not found"

step "Info.plist"
PLIST="$BUILT_APP/Contents/Info.plist"
pb() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true; }
SHORT="$(pb CFBundleShortVersionString)"; BV="$(pb CFBundleVersion)"
ICON_FILE="$(pb CFBundleIconFile)"; ICON_NAME="$(pb CFBundleIconName)"
echo "CFBundleShortVersionString=$SHORT CFBundleVersion=$BV CFBundleIconFile=$ICON_FILE CFBundleIconName=$ICON_NAME"
[[ "$SHORT" == "$VERSION" ]] || fail "CFBundleShortVersionString is '$SHORT', expected '$VERSION'"
[[ "$BV" == "$BUILD" ]] || fail "CFBundleVersion is '$BV', expected '$BUILD'"
[[ "$ICON_NAME" == "AppIcon" && -f "$BUILT_APP/Contents/Resources/AppIcon.icns" ]] || fail "app icon missing"

step "Signature"
codesign --verify --deep --strict --verbose=2 "$BUILT_APP"
SIGN_INFO="$(codesign -dvv "$BUILT_APP" 2>&1)"
echo "$SIGN_INFO" | grep -E "^(Identifier|Authority|TeamIdentifier|Signed Time|Timestamp)=" || true
TEAM="$(echo "$SIGN_INFO" | sed -n 's/^TeamIdentifier=//p')"
[[ "$TEAM" == "$EXPECTED_TEAM" ]] || fail "TeamIdentifier is '$TEAM', expected $EXPECTED_TEAM"
# Informational: Gatekeeper rejects it until it is Developer ID signed and notarized.
echo "Gatekeeper (expected to reject an Apple Development build): $(spctl --assess --type execute "$BUILT_APP" 2>&1 || true)"

step "dist/"
mkdir -p "$DIST_DIR"
DIST_APP="$DIST_DIR/$APP_NAME.app"
rm -rf "$DIST_APP"
ditto "$BUILT_APP" "$DIST_APP"
codesign --verify --deep --strict "$DIST_APP"
echo "$DIST_APP"

step "DMG"
DMG="$DIST_DIR/$APP_NAME-$VERSION.dmg"
STAGING="$DIST_DIR/.dmg-staging"
rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"
ditto "$BUILT_APP" "$STAGING/$APP_NAME.app"
DMG_ARGS=(
  --volname "$APP_NAME"
  --volicon "$BUILT_APP/Contents/Resources/AppIcon.icns"
  --window-pos 200 120
  --window-size 560 340
  --icon-size 112
  --icon "$APP_NAME.app" 140 160
  --hide-extension "$APP_NAME.app"
  --app-drop-link 420 160
  --no-internet-enable
)
[[ "${DMG_FINDER_LAYOUT:-0}" == "1" ]] || DMG_ARGS+=(--skip-jenkins)
if ! create-dmg "${DMG_ARGS[@]}" "$DMG" "$STAGING" >"$DIST_DIR/.create-dmg.log" 2>&1; then
  tail -20 "$DIST_DIR/.create-dmg.log" >&2
  fail "create-dmg failed"
fi
rm -rf "$STAGING" "$DIST_DIR/.create-dmg.log"
hdiutil verify -quiet "$DMG"

step "Mount check"
MOUNT_POINT="$(mktemp -d /tmp/dualdesk-dmg.XXXXXX)"
cleanup() { hdiutil detach -quiet "$MOUNT_POINT" 2>/dev/null || true; rmdir "$MOUNT_POINT" 2>/dev/null || true; }
trap cleanup EXIT
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$MOUNT_POINT" "$DMG" >/dev/null
ls -l "$MOUNT_POINT"
[[ -d "$MOUNT_POINT/$APP_NAME.app" ]] || fail "$APP_NAME.app not in the DMG"
[[ -L "$MOUNT_POINT/Applications" && "$(readlink "$MOUNT_POINT/Applications")" == "/Applications" ]] \
  || fail "Applications link not in the DMG"
codesign --verify --deep --strict "$MOUNT_POINT/$APP_NAME.app"
MOUNTED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MOUNT_POINT/$APP_NAME.app/Contents/Info.plist")"
[[ "$MOUNTED_VERSION" == "$VERSION" ]] || fail "DMG app version is '$MOUNTED_VERSION'"
echo "DMG app: signature valid, version $MOUNTED_VERSION"
hdiutil detach -quiet "$MOUNT_POINT"
rmdir "$MOUNT_POINT"
trap - EXIT

step "Done"
echo "App: $DIST_APP"
echo "DMG: $DMG ($(du -h "$DMG" | cut -f1 | tr -d ' '), $(stat -f %z "$DMG") bytes)"
SHA="$(shasum -a 256 "$DMG" | cut -d' ' -f1)"
echo "SHA-256: $SHA"
echo "$SHA  $(basename "$DMG")" >"$DMG.sha256"
