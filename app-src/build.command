#!/bin/zsh

set -e

cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
APP="$ROOT/Что я ел.app"
APP_SRC="$ROOT/app-src"
SWIFTC="/usr/bin/swiftc"

if [ ! -x "$SWIFTC" ]; then
  echo "Не найден компилятор Swift. Он входит в Command Line Tools для macOS."
  exit 1
fi

case "$(uname -m)" in
  arm64) TARGET="arm64-apple-macos13.0" ;;
  x86_64) TARGET="x86_64-apple-macos13.0" ;;
  *) echo "Неизвестная архитектура: $(uname -m)"; exit 1 ;;
esac

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
BUILD_TMP="$APP_SRC/.build"
rm -rf "$BUILD_TMP"
mkdir -p "$BUILD_TMP/module-cache"
export CLANG_MODULE_CACHE_PATH="$BUILD_TMP/module-cache"

"$SWIFTC" -O -swift-version 5 -target "$TARGET" -framework AppKit -framework WebKit -framework UniformTypeIdentifiers \
  -module-cache-path "$BUILD_TMP/module-cache" \
  -o "$APP/Contents/MacOS/chto-ya-el" "$APP_SRC/main.swift"

cp "$APP_SRC/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>ru</string>
  <key>CFBundleDisplayName</key><string>Что я ел</string>
  <key>CFBundleExecutable</key><string>chto-ya-el</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>local.chto-ya-el.diary</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Что я ел</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>ProjectPath</key><string>$ROOT</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "$APP/Contents/PkgInfo"

/usr/bin/codesign --force --sign - "$APP" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "$APP"

rm -rf "$BUILD_TMP"

echo "Готово: $APP"
