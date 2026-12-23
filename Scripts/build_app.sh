#!/bin/bash
# Build the app: compile with SwiftPM, then assemble a standard macOS app bundle.
set -euo pipefail
cd "$(dirname "$0")/.."

# Product name shown to users: bundle, executable, Dock / Finder / menus, Services item, Info.plist texts.
# The one place to change it in this script (Scripts/make_dmg.sh has its own APP_NAME; keep them in step).
# Not the bundle identifier below (com.cloudferry.app), which must stay the same so settings carry over.
APP_NAME="Gigaferry"

# Prefer the Command Line Tools toolchain (works even if Xcode's license hasn't been accepted).
if [ -d /Library/Developer/CommandLineTools ]; then
  export DEVELOPER_DIR=/Library/Developer/CommandLineTools
fi

CONFIG="${1:-release}"
APP="${GIGAFERRY_APP_OUT:-build/${APP_NAME}.app}"   # override to build next to a copy that is still running
BIN_NAME="$APP_NAME"          # executable inside the bundle (what Activity Monitor shows)
SPM_PRODUCT="$APP_NAME"     # SwiftPM target / module name (Package.swift)

# Monospaced fonts must come from MonoFonts (Typo.osd / Typo.number / Typo.metric / Theme.mono): the AppKit
# factories can return nil under load, and Swift won't let a direct call check for it (see MonoFonts.swift).
if direct=$(grep -rnE 'monospaced(Digit)?SystemFont\(ofSize' Sources | grep -v '/MonoFonts\.swift:'); then
  echo "error: call Typo.osd / Typo.number / Typo.metric instead of the AppKit monospaced font factories:" >&2
  echo "$direct" >&2
  exit 1
fi

echo "==> swift build ($CONFIG)"
swift build -c "$CONFIG"
BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)/$SPM_PRODUCT"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_PATH" "$APP/Contents/MacOS/$BIN_NAME"
# SwiftPM stamps the binary with SDK 13.0, which makes macOS 26+ treat the app as legacy and turn off
# the Liquid Glass look. Stamp the real SDK version (the minimum OS stays 13.0).
SDK_VER="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo "")"
if [ -n "$SDK_VER" ] && command -v vtool >/dev/null; then
  vtool -set-build-version macos 13.0 "$SDK_VER" -replace -output "$APP/Contents/MacOS/$BIN_NAME.tmp" "$APP/Contents/MacOS/$BIN_NAME" \
    && mv "$APP/Contents/MacOS/$BIN_NAME.tmp" "$APP/Contents/MacOS/$BIN_NAME" && echo "  stamped SDK $SDK_VER (enables Liquid Glass)"
fi

# Bundle rclone so the app is self-contained (downloaded and checksum-verified on first build)
[ -x Vendor/rclone ] || ./Scripts/fetch_rclone.sh
if [ -f Vendor/rclone ]; then
  cp Vendor/rclone "$APP/Contents/Resources/rclone"
  chmod +x "$APP/Contents/Resources/rclone"
  echo "  bundled rclone ($(du -h Vendor/rclone | awk '{print $1}'))"
fi

echo "==> App icon"
ICONSET="build/${APP_NAME}.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
if [ -f Resources/AppIcon.png ]; then
  # Scale the 1024px artwork (Resources/AppIcon.png) to every iconset size
  for spec in 16:icon_16x16 32:icon_16x16@2x 32:icon_32x32 64:icon_32x32@2x 128:icon_128x128 256:icon_128x128@2x \
              256:icon_256x256 512:icon_256x256@2x 512:icon_512x512 1024:icon_512x512@2x; do
    px="${spec%%:*}"; name="${spec#*:}"
    sips -z "$px" "$px" Resources/AppIcon.png --out "$ICONSET/$name.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/${APP_NAME}.icns" && echo "  icon OK (Resources/AppIcon.png)" || echo "  iconutil failed, skipping icon"
elif GIGAFERRY_MAKEICON="$ICONSET" "$BIN_PATH" >/dev/null 2>&1 && ls "$ICONSET"/*.png >/dev/null 2>&1; then
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/${APP_NAME}.icns" 2>/dev/null && echo "  icon OK (drawn in code)" || echo "  iconutil failed, skipping icon"
else
  echo "  icon rendering failed, skipping"
fi
for f in LogoTile.png MenuGlyph.png; do [ -f "Resources/$f" ] && cp "Resources/$f" "$APP/Contents/Resources/$f"; done
rm -rf "$ICONSET"

# UI translations other than English / Simplified Chinese (Resources/Localizations/<code>.json; see Scripts/i18n_check.py)
LANGS=""
for f in Resources/Localizations/*.json; do
  [ -f "$f" ] || continue
  case "$f" in *.missing.json) continue ;; esac
  mkdir -p "$APP/Contents/Resources/Localizations"
  cp "$f" "$APP/Contents/Resources/Localizations/"
  LANGS="$LANGS $(basename "$f" .json)"
done
[ -n "$LANGS" ] && echo "  translations:$LANGS" || echo "  translations: none (English and Simplified Chinese only)"

# Finder's right-click items for a Gigaferry NAS. The NAS server isn't public yet, so they are left out unless asked
# for (GIGAFERRY_NAS_SERVICES=1): macOS shows them to everyone, paired or not.
NAS_SERVICES=""
if [ "${GIGAFERRY_NAS_SERVICES:-0}" = 1 ]; then
  for item in "Copy to NAS with ${APP_NAME}…|copyToNASWithGigaferry" "Back up to NAS and Google Drive|backupToNASAndGoogleWithGigaferry"; do
    NAS_SERVICES+="    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>${item%%|*}</string></dict>
      <key>NSMessage</key><string>${item##*|}</string>
      <key>NSPortName</key><string>${APP_NAME}</string>
      <key>NSRequiredContext</key><dict/>
      <key>NSSendFileTypes</key><array><string>public.item</string></array>
    </dict>
"
  done
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key><string>com.cloudferry.app</string><!-- unchanged since the first version: same id = same settings, permissions, login item -->
  <key>CFBundleExecutable</key><string>${APP_NAME}</string>
  <key>CFBundleIconFile</key><string>${APP_NAME}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>21</string>
  <key>CFBundleShortVersionString</key><string>1.8.0</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Folder or file to back up</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.folder</string>
        <string>public.volume</string>
        <string>public.item</string>
      </array>
    </dict>
  </array>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Upload to Google Drive with ${APP_NAME}…</string></dict>
      <key>NSMessage</key><string>uploadWithGigaferry</string>
      <key>NSPortName</key><string>${APP_NAME}</string>
      <key>NSRequiredContext</key><dict/>
      <key>NSSendFileTypes</key><array><string>public.item</string></array>
    </dict>
${NAS_SERVICES}  </array>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHumanReadableCopyright</key><string>${APP_NAME} · MIT License · a front-end for rclone (MIT).</string>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>NSLocalNetworkUsageDescription</key><string>${APP_NAME} connects to Gigaferry NAS on your local network to send downloads to it and show its queue.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>${APP_NAME} reads your memory cards and drives to back them up to the cloud. It never changes or deletes anything on them.</string>
  <key>NSNetworkVolumesUsageDescription</key><string>${APP_NAME} reads files on network drives you choose to back up. It never changes or deletes anything on them.</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> Ad-hoc signing (bundled rclone first, then the app)"
if [ -f "$APP/Contents/Resources/rclone" ]; then
  codesign --force -s - "$APP/Contents/Resources/rclone" 2>/dev/null || true
fi
codesign --force -s - "$APP" 2>/dev/null || true

echo "==> Done: $APP"
echo "Run: open '$PWD/$APP'"
