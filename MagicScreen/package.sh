#!/bin/zsh
# Fills "To Share": the Mac installer, the Android app, the Windows test version and short guides.
# Run ./build.sh, Android/build.sh and ../MagicScreenWindows/build.sh first.
set -e
cd "${0:A:h}"
OUT="To Share"; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$OUT" "$T/Magic Screen"
codesign --verify --deep --strict "Magic Screen.app"
if LC_ALL=C grep -raq -- "--accessory" "Magic Screen.app"; then echo "Stopped: this is the test copy"; exit 1; fi
if unzip -l "Magic Screen for Android.apk" | grep -q TestPort || unzip -p "Magic Screen for Android.apk" classes.dex | LC_ALL=C grep -aq "magicscreen/TestPort;"; then echo "Stopped: this is the Android test copy"; exit 1; fi
ditto "Magic Screen.app" "$T/Magic Screen/Magic Screen.app"; ln -s /Applications "$T/Magic Screen/Applications"; cp "Stores/Read Me First.txt" "$T/Magic Screen/"
hdiutil create -quiet -ov -volname "Magic Screen" -srcfolder "$T/Magic Screen" -fs HFS+ -format UDZO "$OUT/Magic Screen for Mac.dmg"
cp "Magic Screen for Android.apk" "Stores/Read Me First.txt" "$OUT/"
for k in "win-x64:" "win-arm64: (Arm)"; do
  d="$T/${k%%:*}/Magic Screen"; mkdir -p "$d"; cp "../MagicScreenWindows/Magic Screen (${k%%:*})/Magic Screen.exe" "$d/"; sed 's/$/\r/' "Stores/Read Me First (Windows).txt" > "$d/Read Me First.txt"
  (cd "$T/${k%%:*}" && zip -qrXy "$T/out.zip" "Magic Screen"); mv "$T/out.zip" "$OUT/Magic Screen for Windows${k#*:} - test.zip"
done
ls -lh "$OUT" | awk 'NR>1{print $5, substr($0, index($0,$9))}'
