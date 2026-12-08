#!/bin/zsh
# Builds ClaudeAccounts.app next to this script. Optional: ./build.sh install
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
cd "${0:A:h}"
APP="build/Claude Accounts.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library -target arm64-apple-macos14 Sources/main.swift \
  -o "$APP/Contents/MacOS/ClaudeAccounts"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Claude Accounts</string>
  <key>CFBundleIdentifier</key><string>local.claude-accounts</string>
  <key>CFBundleExecutable</key><string>ClaudeAccounts</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSAppleEventsUsageDescription</key><string>Passes your browser sign-in link to the right Claude account window.</string>
  <key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>Claude sign-in relay</string><key>CFBundleURLSchemes</key><array><string>claude</string></array></dict></array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
echo "Built $APP"
if [[ "${1:-}" == "install" ]]; then
  rm -rf "/Applications/Claude Accounts.app"
  cp -R "$APP" /Applications/
  echo "Installed to /Applications/Claude Accounts.app"
fi
