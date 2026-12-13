#!/bin/zsh
# Builds MailToClipboard.app (tiny Swift menu-bar app, no Xcode required —
# Command Line Tools' swiftc is enough), runs its self-tests, ad-hoc signs it.
#
#   ./build.sh             -> build/MailToClipboard.app
#   ./build.sh --install   -> also copies it to /Applications
set -euo pipefail

cd "$(dirname "$0")"
APP_NAME="MailToClipboard"
BUILD_DIR="$PWD/build"
APP_DIR="$BUILD_DIR/$APP_NAME.app"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

SDK_PATH="$(xcrun --show-sdk-path)"
echo "Building for arm64 (Apple silicon)…"
swiftc -O \
  -target arm64-apple-macos13.0 \
  -sdk "$SDK_PATH" \
  -framework AppKit -framework Carbon \
  -o "$APP_DIR/Contents/MacOS/$APP_NAME" \
  Sources/main.swift

cp Sources/Info.plist "$APP_DIR/Contents/Info.plist"
cp Sources/AppIcon.icns "$APP_DIR/Contents/Resources/AppIcon.icns"
chmod +x "$APP_DIR/Contents/MacOS/$APP_NAME"

echo "Running self-tests…"
"$APP_DIR/Contents/MacOS/$APP_NAME" --self-test

echo "Ad-hoc signing…"
codesign --force --deep --sign - --identifier com.mailtoai.mailtoclipboard "$APP_DIR"
codesign --verify --strict "$APP_DIR"

if [[ "${1:-}" == "--install" ]]; then
  echo "Installing to /Applications…"
  # Quit the running copy first so the bundle can be replaced cleanly.
  pkill -x "$APP_NAME" 2>/dev/null || true
  rm -rf "/Applications/$APP_NAME.app"
  ditto "$APP_DIR" "/Applications/$APP_NAME.app"
  echo "Installed: /Applications/$APP_NAME.app"
else
  echo "Built: $APP_DIR"
fi

echo "Done."
