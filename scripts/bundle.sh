#!/bin/zsh
# Builds CodeReview.app (Release) from CodeReview.xcodeproj into ./build/CodeReview.app
set -euo pipefail
cd "$(dirname "$0")/.."

DERIVED=build/DerivedData
xcodebuild -project CodeReview.xcodeproj -scheme CodeReview -configuration Release \
  -derivedDataPath "$DERIVED" -quiet build

APP=build/CodeReview.app
rm -rf "$APP"
cp -R "$DERIVED/Build/Products/Release/CodeReview.app" "$APP"

# Stable signature → Keychain "Always Allow" survives rebuilds (the project signs ad-hoc, which changes every build).
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 '"Apple Development' | sed -E 's/.*"(.*)"/\1/')}"
if [[ -n "$IDENTITY" ]]; then
  codesign --force --options runtime --sign "$IDENTITY" "$APP" >/dev/null
  echo "Podepsáno: $IDENTITY"
else
  echo "Podepsáno ad-hoc (Klíčenka se po každém buildu zeptá znovu)"
fi
echo "Hotovo: $APP"
