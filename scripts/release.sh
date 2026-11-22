#!/bin/bash
# Builds an ad-hoc signed, universal Hostdeck.app and packs it into dist/Hostdeck-<version>.dmg.
# Usage: scripts/release.sh <version>
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$PWD

VERSION=${1:?usage: scripts/release.sh <version>}
DD="$ROOT/DerivedData/Release-dist"
APP="$DD/Build/Products/Release/Hostdeck.app"
DMG="$ROOT/dist/Hostdeck-$VERSION.dmg"

fail() { echo "release: $*" >&2; exit 1; }

TAG=$(git describe --exact-match --tags HEAD 2>/dev/null || true)
[ "$TAG" = "v$VERSION" ] || fail "HEAD is not tagged v$VERSION (found: ${TAG:-no tag}); tag the release commit first: git tag v$VERSION"

[ -z "$(git status --porcelain)" ] || fail "working tree is not clean"

PROJECT_VERSION=$(sed -n 's/^ *MARKETING_VERSION: *//p' project.yml | tr -d '"' | head -n1)
[ "$VERSION" = "$PROJECT_VERSION" ] || fail "version $VERSION differs from MARKETING_VERSION $PROJECT_VERSION in project.yml"
BUILD=$(git rev-list --count HEAD)

xcodegen

# Clean product every time: incremental builds can leave stale package resource bundles.
rm -rf "$DD"
xcodebuild -project Hostdeck.xcodeproj -scheme Hostdeck -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DD" \
  CURRENT_PROJECT_VERSION="$BUILD" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  DEBUG_INFORMATION_FORMAT=dwarf \
  "OTHER_LDFLAGS=\$(inherited) -Wl,-S" \
  "OTHER_SWIFT_FLAGS=\$(inherited) -file-prefix-map $ROOT=." \
  "OTHER_CFLAGS=\$(inherited) -ffile-prefix-map=$ROOT=. -fdebug-prefix-map=$ROOT=." \
  build -skipPackagePluginValidation
[ -d "$APP" ] || fail "built app not found"

codesign --force --deep -s - "$APP"

# Checks
BIN="$APP/Contents/MacOS/Hostdeck"
ARCHS=$(lipo -archs "$BIN")
case " $ARCHS " in *" x86_64 "*) ;; *) fail "missing x86_64 (got: $ARCHS)";; esac
case " $ARCHS " in *" arm64 "*) ;; *) fail "missing arm64 (got: $ARCHS)";; esac

SIG=$(codesign -dv "$APP" 2>&1)
echo "$SIG" | grep -q 'Signature=adhoc' || fail "signature is not ad-hoc"
echo "$SIG" | grep -q 'TeamIdentifier=not set' || fail "app carries a TeamIdentifier"
codesign --verify --strict --deep "$APP" || fail "codesign verification failed"

PLIST="$APP/Contents/Info.plist"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")" = "$VERSION" ] || fail "CFBundleShortVersionString != $VERSION"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")" = "$BUILD" ] || fail "CFBundleVersion != $BUILD"

[ -d "$APP/Contents/Resources/uk.lproj" ] || fail "Contents/Resources has no uk.lproj"
BUNDLES=$(find "$APP" -type d -name 'HostdeckKit_*.bundle')
[ -n "$BUNDLES" ] || fail "no HostdeckKit_*.bundle in the app"
while IFS= read -r b; do
  for l in en uk; do
    [ -n "$(find "$b" -type d -name "$l.lproj" -print -quit)" ] || fail "$b has no $l.lproj"
  done
done <<< "$BUNDLES"

# Personal data (patterns are split so this file itself stays clean).
FORBIDDEN="4837ZP""4577|JXN7T4""LFHY|next""door|users-Mac""Book|MacBook""Pro16|/Users""/user"
if grep -rIaEl "$FORBIDDEN" "$APP"; then fail "personal data found in the app bundle"; fi

# dmg
STAGING=$(mktemp -d)
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP" "$STAGING/Hostdeck.app"
ln -s /Applications "$STAGING/Applications"
mkdir -p dist
rm -f "$DMG"
hdiutil create -volname Hostdeck -srcfolder "$STAGING" -ov -format UDZO "$DMG"

shasum -a 256 "$DMG"
