#!/bin/zsh
# Builds "Magic Screen.app" for Apple silicon. "./build.sh test" makes a copy that can send a test picture without the Screen Recording permission.
set -e
cd "${0:A:h}"
if [ "$1" = test ]; then NAME="Magic Screen Test"; ID=local.magicscreen.test; FLAGS=(-D TESTCOPY); WORK=.build/test; else NAME="Magic Screen"; ID=local.magicscreen; FLAGS=(); WORK=.build; fi
APP="$WORK/$NAME.app"; FINAL="$NAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
if [ -f Mac/AppIcon.icns ]; then cp Mac/AppIcon.icns "$APP/Contents/Resources/"; fi
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>MagicScreen</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIdentifier</key><string>$ID</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.6</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSLocalNetworkUsageDescription</key><string>To find your iPad, iPhone or Android device on the same Wi-Fi and send the extra screen to it.</string>
<key>NSBonjourServices</key><array><string>_magicscreen._tcp</string></array>
<key>NSScreenCaptureUsageDescription</key><string>To send the extra screen to your iPad, iPhone or Android device.</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PL
clang -O2 -Wall -target arm64-apple-macosx14.0 -c Mac/USB.c -o $WORK/USB.o
swiftc $FLAGS -O -wmo -Xlinker -dead_strip -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 -import-objc-header Mac/VirtualDisplay.h Shared/*.swift Mac/*.swift $WORK/USB.o -framework IOKit -o "$APP/Contents/MacOS/MagicScreen"
strip -x "$APP/Contents/MacOS/MagicScreen"
xattr -cr "$APP"
# The same certificate as the other apps, so macOS keeps the permission after an update.
codesign --force --timestamp=none --sign FADBA9183B3E97237014F6D2A4FEE2C3BE997318 "$APP"
OLD="$WORK/previous"
if [ -d "$OLD" ]; then rm -r "$OLD"; fi
if [ -d "$FINAL" ]; then mv "$FINAL" "$OLD"; fi
mv "$APP" "$FINAL"
if [ "$1" = test ]; then mv "$FINAL" "$WORK/$FINAL"; FINAL="$WORK/$FINAL"; fi
echo "Built $FINAL"
