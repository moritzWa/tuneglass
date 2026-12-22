#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
app=${1:?usage: package.sh NEW_APP_PATH}
[ ! -e "$app" ] || { echo "Refusing to overwrite $app" >&2; exit 1; }
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$root/build/tuneglass" "$app/Contents/MacOS/tuneglass"
[ ! -f "$root/assets/Tuneglass.icns" ] || cp "$root/assets/Tuneglass.icns" "$app/Contents/Resources/Tuneglass.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>tuneglass</string>
<key>CFBundleIdentifier</key><string>com.moritz.tuneglass</string>
<key>CFBundleName</key><string>Tuneglass</string>
<key>CFBundleDisplayName</key><string>Tuneglass</string>
<key>CFBundleIconFile</key><string>Tuneglass</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Tuneglass reads your SoundCloud login from a soundcloud.com tab in Chrome so it can play your SoundCloud playlists.</string>
</dict></plist>
PLIST
identity=${TUNEGLASS_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Developer ID Application:/ {print $2; exit}')}
if [ "${identity:--}" = "-" ]; then
    codesign --force --sign - "$app"
else
    codesign --force --options runtime --timestamp --sign "$identity" "$app"
fi
codesign --verify --strict "$app"
