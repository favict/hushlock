#!/bin/zsh
# Builds a universal Hushlock.app signed with a Developer ID, has Apple notarize it, staples
# the ticket, and creates a *draft* GitHub release with the zip. Publish the draft yourself.
#
#   Hushlock/release.sh        version and tag come from Resources/Info.plist (v<version>)
#
# One-time setup (see README, "Releasing"): a "Developer ID Application" certificate in the
# keychain, and notary credentials saved with `xcrun notarytool store-credentials`.
#
# Environment:
#   CODESIGN_IDENTITY   default: the first "Developer ID Application" identity
#   NOTARY_PROFILE      default: hushlock-notary
#   GH_REPO             default: favict/hushlock
set -euo pipefail
cd "${0:A:h}"

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
TAG="v$VERSION"
PROFILE="${NOTARY_PROFILE:-hushlock-notary}"
REPO="${GH_REPO:-favict/hushlock}"
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/{print $2; exit}')}"

fail() { echo "release: $*" >&2; exit 1; }
[[ -n "$IDENTITY" ]] || fail "no Developer ID Application certificate found (see README, Releasing)"
# The release must be exactly the code behind its tag: committed and pushed.
[[ -z "$(git status --porcelain)" ]] || fail "commit your changes first"
git fetch -q "$(git rev-parse --abbrev-ref '@{upstream}' | cut -d/ -f1)"
git merge-base --is-ancestor HEAD '@{upstream}' || fail "push this commit first"
gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1 && fail "release $TAG exists; raise CFBundleShortVersionString"

echo "Building Hushlock $VERSION (arm64 + x86_64), signed with: $IDENTITY"
ARCHS="arm64 x86_64" CODESIGN_IDENTITY="$IDENTITY" ./build.sh
APP=build/Hushlock.app
codesign --verify --strict "$APP"
echo "Architectures: $(lipo -archs "$APP/Contents/MacOS/Hushlock")"

ZIP="build/Hushlock-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "Submitting to Apple for notarization (usually a few minutes)…"
RESULT=$(xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait --output-format json)
STATUS=$(plutil -extract status raw -o - - <<< "$RESULT")
if [[ "$STATUS" != "Accepted" ]]; then
  ID=$(plutil -extract id raw -o - - <<< "$RESULT" 2>/dev/null || echo "?")
  fail "notarization $STATUS. Details: xcrun notarytool log $ID --keychain-profile $PROFILE"
fi

xcrun stapler staple "$APP"
spctl --assess --type execute --verbose "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"   # zip again, now with the ticket stapled
SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
rm -rf "$APP"                             # keep Launchpad to the installed copy

gh release create "$TAG" "$ZIP" --repo "$REPO" --draft --target "$(git rev-parse HEAD)" \
  --title "Hushlock $VERSION" \
  --notes "SHA-256 of Hushlock-$VERSION.zip: \`$SHA\`"
rm -f "$ZIP"
echo "Draft release $TAG created on $REPO. Review it on GitHub and publish it."
