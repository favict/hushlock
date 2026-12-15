#!/bin/zsh
# Builds Hushlock.app with swiftc (no Xcode project, no dependencies).
#
#   ./build.sh            build into ./build/Hushlock.app
#   ./build.sh install    build and copy to ~/Applications
#
# Signing: Input Monitoring grants are tied to the code signature. With an ad-hoc
# signature every rebuild looks like a new app and must be re-granted. Set
# CODESIGN_IDENTITY (e.g. "Apple Development: …") to keep the grant across rebuilds;
# otherwise the first Apple Development identity found is used, else ad-hoc.
set -euo pipefail
cd "${0:A:h}"

APP=build/Hushlock.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"   # regenerate with Resources/make-icon.swift

swiftc -O -swift-version 5 ${=SWIFTC_FLAGS:-} \
  -target arm64-apple-macos14.0 \
  -framework AppKit -framework CoreAudio -framework IOKit -framework Carbon -framework ServiceManagement \
  Sources/*.swift -o "$APP/Contents/MacOS/Hushlock"

IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')}"
if [[ -n "$IDENTITY" ]]; then
  codesign --force --options runtime --sign "$IDENTITY" "$APP"
  echo "Signed with: $IDENTITY"
else
  codesign --force --sign - "$APP"
  echo "Signed ad-hoc (Input Monitoring must be re-granted after each rebuild)"
fi

if [[ "${1:-}" == "install" ]]; then
  DEST=~/Applications/Hushlock.app
  STAGE=~/Applications/.Hushlock.app.new
  mkdir -p ~/Applications
  # Stage and verify the new copy before touching the installed one.
  rm -rf "$STAGE"
  cp -R "$APP" "$STAGE"
  codesign --verify "$STAGE"
  # Let a running copy quit cleanly (it removes its remap and darkens the LED), up to 5 s.
  if pkill -x Hushlock 2>/dev/null; then
    for _ in {1..50}; do pgrep -x Hushlock >/dev/null || break; sleep 0.1; done
    if pgrep -x Hushlock >/dev/null; then
      echo "Hushlock did not quit; the installed copy was left unchanged" >&2
      rm -rf "$STAGE"; exit 1
    fi
  fi
  rm -rf "$DEST.old"
  [[ -e "$DEST" ]] && mv "$DEST" "$DEST.old"
  if ! mv "$STAGE" "$DEST"; then
    [[ -e "$DEST.old" ]] && mv "$DEST.old" "$DEST"   # put the previous copy back
    echo "Install failed; the previous copy was restored" >&2
    exit 1
  fi
  rm -rf "$DEST.old"
  # Remove the build copy so Launchpad and Spotlight show only the installed app.
  LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  [[ -x "$LSREGISTER" ]] && "$LSREGISTER" -u "$APP" 2>/dev/null || true
  rm -rf "$APP"
  echo "Installed to $DEST. Start it with: open $DEST"
else
  echo "Built $APP"
fi
