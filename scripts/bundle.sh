#!/bin/zsh
# Builds CodeReview.app (release) into ./build
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP=build/CodeReview.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/CodeReview "$APP/Contents/MacOS/CodeReview"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>CodeReview</string>
    <key>CFBundleDisplayName</key><string>Code Review</string>
    <key>CFBundleIdentifier</key><string>cz.codereview.app</string>
    <key>CFBundleExecutable</key><string>CodeReview</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
</dict>
</plist>
PLIST
# App icon: Resources/AppIcon.icon is an Icon Composer document. actool compiles it into Assets.car (layered icon for
# macOS 26+) and AppIcon.icns (flat fallback for older systems).
if ! xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --app-icon AppIcon --platform macosx \
     --minimum-deployment-target 14.0 --output-partial-info-plist "$(mktemp)" >/dev/null 2>&1; then
  echo "Ikonu se nepodařilo zkompilovat (chybí Xcode 26+?) – aplikace bude bez ikony."
fi
# Stable signature → Keychain "Always Allow" survives rebuilds (ad-hoc signatures change with every build).
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 '"Apple Development' | sed -E 's/.*"(.*)"/\1/')}"
if [[ -n "$IDENTITY" ]]; then
  codesign --force --sign "$IDENTITY" "$APP" >/dev/null
  echo "Podepsáno: $IDENTITY"
else
  codesign --force --sign - "$APP" >/dev/null
  echo "Podepsáno ad-hoc (Klíčenka se po každém buildu zeptá znovu)"
fi
echo "Hotovo: $APP"
