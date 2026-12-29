#!/bin/sh
# Builds Traffic.app. Pass a folder to put it in; the default is dist.
# Set SIGN to a certificate, so that macOS keeps the app's permissions from one build to the next.
# Set SCRATCH to keep the intermediate build files somewhere else.
set -e
cd "$(dirname "$0")"
out="${1:-dist}"
scratch="${SCRATCH:-.build}"
swift build -c release --scratch-path "$scratch"
app="$out/Traffic.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp AppIcon.icns "$app/Contents/Resources/"
# Remove the old files first. Writing over a program that is running makes macOS kill it.
rm -f "$app/Contents/MacOS/Traffic" "$app/Contents/MacOS/traffic-log"
cp "$scratch/release/Traffic" "$scratch/release/traffic-log" "$app/Contents/MacOS/"
cat > "$app/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Traffic</string>
<key>CFBundleIdentifier</key><string>local.traffic</string>
<key>CFBundleExecutable</key><string>Traffic</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
codesign --force --sign "${SIGN:--}" "$app/Contents/MacOS/traffic-log"
codesign --force --sign "${SIGN:--}" "$app"
echo "$app"
