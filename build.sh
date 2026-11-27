#!/bin/zsh
# Builds "UC Keepalive.app" as a universal binary (Apple silicon + Intel).
#   ./build.sh           build into ./build and zip it into ./dist
#   ./build.sh install   also install into ~/Applications and launch it
#
# Signing: uses a "Developer ID Application" certificate from your keychain if there is one
# (hardened runtime + secure timestamp), otherwise an ad-hoc signature.
# Notarization: if a notarytool keychain profile named $NOTARY_PROFILE (default
# "uc-keepalive") exists, the zip is sent to Apple, and the approval is stapled to the app.
# Create the profile once with:
#   xcrun notarytool store-credentials uc-keepalive --apple-id <your Apple ID> --team-id <TEAMID>
set -e
cd "$(dirname "$0")"
APP="UC Keepalive.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
ZIP="dist/UC-Keepalive-$VERSION.zip"
NOTARY_PROFILE=${NOTARY_PROFILE:-uc-keepalive}

rm -rf build dist
mkdir -p "build/$APP/Contents/MacOS" dist
cp Info.plist "build/$APP/Contents/Info.plist"

for arch in arm64 x86_64; do
  swiftc -O -target $arch-apple-macos13.0 main.swift -o build/uc-keepalive-$arch
done
lipo -create build/uc-keepalive-arm64 build/uc-keepalive-x86_64 \
  -output "build/$APP/Contents/MacOS/uc-keepalive"
rm build/uc-keepalive-*

IDENTITY=$(security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"')
if [[ -n "$IDENTITY" ]]; then
  echo "Signing with: $IDENTITY"
  codesign -s "$IDENTITY" -f --options runtime --timestamp "build/$APP"
else
  echo "No Developer ID Application certificate found: ad-hoc signing (not notarizable)"
  codesign -s - -f "build/$APP"
fi
codesign --verify --strict "build/$APP"

ditto -c -k --keepParent "build/$APP" "$ZIP"

if [[ -n "$IDENTITY" ]] && xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  echo "Notarizing with keychain profile '$NOTARY_PROFILE' (usually takes a few minutes)…"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "build/$APP"
  rm "$ZIP"
  ditto -c -k --keepParent "build/$APP" "$ZIP"   # re-zip with the stapled approval inside
  spctl --assess --type execute -v "build/$APP"
elif [[ -n "$IDENTITY" ]]; then
  echo "Skipping notarization: no notarytool profile '$NOTARY_PROFILE' (see the top of this script)"
fi
echo "Built build/$APP and $ZIP"

if [[ "$1" == "install" ]]; then
  osascript -e 'quit app "UC Keepalive"' 2>/dev/null || true
  pkill -f "Contents/MacOS/uc-keepalive" 2>/dev/null || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/"$APP"
  cp -R "build/$APP" ~/Applications/
  open ~/Applications/"$APP"
  echo "Installed and launched ~/Applications/$APP"
fi
