#!/bin/zsh
# Builds "Magic Screen for Android.apk" with Google's own tools only. "./build.sh test" makes a copy that also takes a pretend cable, for testing.
set -e
cd "${0:A:h}"
T=~/Library/Android; export JAVA_HOME=$T/jdk/Contents/Home; B=$T/sdk/build-tools/36.0.0; J=$T/sdk/platforms/android-36/android.jar
VERSION=0.6; NUMBER=6
W=../.build/android; OUT="../Magic Screen for Android.apk"; EXTRA=(); FLAG=()
if [ "$1" = test ]; then W=../.build/android-test; OUT="$W/test.apk"; EXTRA=(test/*.java); FLAG=(--debug-mode); fi
mkdir -p $W; rm -rf $W/gen $W/classes $W/dex; mkdir -p $W/gen $W/classes $W/dex
$B/aapt2 compile --dir res -o $W/res.zip
$B/aapt2 link -o $W/base.apk -I $J --manifest AndroidManifest.xml --java $W/gen --min-sdk-version 26 --target-sdk-version 36 --version-code $NUMBER --version-name $VERSION $FLAG $W/res.zip
$JAVA_HOME/bin/javac -nowarn -Xlint:-options -source 17 -target 17 -classpath $J -d $W/classes $W/gen/com/nhajuly/magicscreen/R.java src/com/nhajuly/magicscreen/*.java $EXTRA 2>&1 | grep -v "^Note:" || true
[ -f $W/classes/com/nhajuly/magicscreen/Main.class ]
$B/d8 --release --min-api 26 --lib $J --output $W/dex $W/classes/com/nhajuly/magicscreen/*.class
(cd $W/dex && zip -q -X ../base.apk classes.dex)
$B/zipalign -f -p 4 $W/base.apk $W/aligned.apk
# The key proves that an update comes from the same maker. Keep a copy of this folder: without it, nobody can update the app.
K=~/Library/Application\ Support/Magic\ Screen/Android\ key
if [ ! -f "$K/key.jks" ]; then
  mkdir -p "$K"; chmod 700 "$K"; (umask 077; openssl rand -hex 24 > "$K/password")
  $JAVA_HOME/bin/keytool -genkeypair -keystore "$K/key.jks" -storepass:file "$K/password" -alias magicscreen -keyalg RSA -keysize 3072 -validity 12000 -dname "CN=Magic Screen" 2>/dev/null; chmod 600 "$K/key.jks"
fi
$B/apksigner sign --ks "$K/key.jks" --ks-pass "file:$K/password" --ks-key-alias magicscreen --out "$OUT" $W/aligned.apk
rm -f "$OUT.idsig"
echo "Built ${OUT:t}, $(( $(stat -f %z "$OUT") / 1024 )) KB"
