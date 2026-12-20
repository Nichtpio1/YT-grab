#!/bin/bash
# Builds YTGrab.app without an Xcode project: Swift + a C bridge + embedded Python 3.13 with yt-dlp.
#   ios/build.sh iphoneos|iphonesimulator VERSION BUILD
# Output: ios/build/<platform>/YTGrab.app (and ios/build/YT-Grab.ipa for iphoneos)
set -euo pipefail

PLATFORM=${1:-iphoneos}
VERSION=${2:-1.0}
BUILD=${3:-1}
ROOT=$(cd "$(dirname "$0")" && pwd)
B="$ROOT/build"
PY_TAG=3.13-b19
PY_VER=3.13
MIN_IOS=16.0
HOST_PY=${HOST_PY:-python3.13}
BUNDLE_ID=com.ytgrab.app

step() { echo; echo "=== $*"; }

# ---------------------------------------------------------------- Python support package
SUPPORT="$B/python-support"
if [ ! -d "$SUPPORT/Python.xcframework" ]; then
  step "Downloading Python $PY_VER for iOS ($PY_TAG)"
  mkdir -p "$SUPPORT"
  curl -fL --retry 4 --connect-timeout 30 -o "$B/python-support.tar.gz" \
    "https://github.com/beeware/Python-Apple-support/releases/download/$PY_TAG/Python-$PY_VER-iOS-support.${PY_TAG#*-}.tar.gz"
  tar -xzf "$B/python-support.tar.gz" -C "$SUPPORT"
  rm "$B/python-support.tar.gz"
fi
XCF="$SUPPORT/Python.xcframework"

if [ "$PLATFORM" = iphoneos ]; then
  SLICE="$XCF/ios-arm64"
  ARCH=arm64
  TARGET="arm64-apple-ios$MIN_IOS"
  PLIST_PLATFORM=iPhoneOS
else
  SLICE=$(ls -d "$XCF"/ios-*-simulator | head -1)
  ARCH=$(uname -m)
  TARGET="$ARCH-apple-ios$MIN_IOS-simulator"
  PLIST_PLATFORM=iPhoneSimulator
fi
[ -d "$SLICE/Python.framework" ] || { echo "error: no Python.framework in $SLICE"; find "$XCF" -maxdepth 3 | head -40; exit 1; }
echo "Support package layout:"; find "$SUPPORT" -maxdepth 4 -type d | grep -v '/Headers/\|/include/\|/encodings\|/site-packages/' | sed "s|$SUPPORT/||" | head -60
# compiled modules are per slice; the pure-Python stdlib may be inside the slice or shared
DYNLOAD=$(find "$SLICE" -type d -name lib-dynload | head -1)
OS_PY=$(find "$SLICE" -name os.py -path "*python$PY_VER/os.py" | head -1)
[ -n "$OS_PY" ] || OS_PY=$(find "$SUPPORT" -name os.py -path "*python$PY_VER/os.py" | head -1)
[ -n "$OS_PY" ] && [ -n "$DYNLOAD" ] || { echo "error: stdlib not found (os.py: '$OS_PY', lib-dynload: '$DYNLOAD')"; exit 1; }
STDLIB_SRC=$(dirname "$OS_PY")
echo "stdlib: ${STDLIB_SRC#$SUPPORT/}   compiled modules: ${DYNLOAD#$SUPPORT/}"
SDK=$(xcrun --sdk "$PLATFORM" --show-sdk-path)
OUT="$B/$PLATFORM"
APP="$OUT/YTGrab.app"
rm -rf "$OUT"
mkdir -p "$APP/Frameworks"

# ---------------------------------------------------------------- compile
step "Compiling the C bridge ($TARGET)"
xcrun --sdk "$PLATFORM" clang -target "$TARGET" -isysroot "$SDK" -F "$SLICE" -O2 -Wall \
  -c "$ROOT/Bridge/pybridge.c" -o "$OUT/pybridge.o"

step "Compiling the Swift app"
xcrun --sdk "$PLATFORM" swiftc -target "$TARGET" -sdk "$SDK" -swift-version 5 -O \
  -parse-as-library -module-name YTGrab \
  -import-objc-header "$ROOT/Bridge/pybridge.h" \
  -F "$SLICE" -framework Python -framework JavaScriptCore \
  "$ROOT"/Sources/*.swift "$OUT/pybridge.o" \
  -Xlinker -rpath -Xlinker @executable_path/Frameworks \
  -o "$APP/YTGrab"

# ---------------------------------------------------------------- Info.plist + icon
step "Info.plist and icon"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" -e "s/__PLATFORM__/$PLIST_PLATFORM/" \
  "$ROOT/Resources/Info.plist" > "$APP/Info.plist"
ASSETS="$OUT/Assets.xcassets"
mkdir -p "$ASSETS/AppIcon.appiconset"
cp "$ROOT/Resources/AppIcon.png" "$ASSETS/AppIcon.appiconset/AppIcon.png"
cat > "$ASSETS/Contents.json" <<'EOF'
{ "info": { "author": "xcode", "version": 1 } }
EOF
cat > "$ASSETS/AppIcon.appiconset/Contents.json" <<'EOF'
{ "images": [ { "filename": "AppIcon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024" } ],
  "info": { "author": "xcode", "version": 1 } }
EOF
if xcrun actool "$ASSETS" --compile "$APP" --platform "$PLATFORM" --minimum-deployment-target "$MIN_IOS" \
     --app-icon AppIcon --output-partial-info-plist "$OUT/icon.plist" \
     --target-device iphone --target-device ipad --output-format human-readable-text >/dev/null; then
  /usr/libexec/PlistBuddy -c "Merge $OUT/icon.plist" "$APP/Info.plist"
else
  echo "warning: actool failed, using plain PNG icons"
  for s in 120 152 167 180; do sips -z $s $s "$ROOT/Resources/AppIcon.png" --out "$APP/AppIcon$s.png" >/dev/null; done
  /usr/libexec/PlistBuddy -c "Add :CFBundleIcons dict" -c "Add :CFBundleIcons:CFBundlePrimaryIcon dict" \
    -c "Add :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconFiles array" \
    -c "Add :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconFiles:0 string AppIcon120" \
    -c "Add :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconFiles:1 string AppIcon180" "$APP/Info.plist"
fi
plutil -lint "$APP/Info.plist"

# ---------------------------------------------------------------- Python
step "Embedding Python"
cp -R "$SLICE/Python.framework" "$APP/Frameworks/"
rm -rf "$APP/Frameworks/Python.framework/Headers" "$APP/Frameworks/Python.framework/include"
mkdir -p "$APP/python/lib/python$PY_VER"
rsync -a --delete \
  --exclude test --exclude tests --exclude idlelib --exclude tkinter --exclude turtledemo \
  --exclude ensurepip --exclude lib2to3 --exclude pydoc_data --exclude '__pycache__' \
  --exclude 'config-*' --exclude '_test*.so' --exclude 'xxlimited*' --exclude '_xx*' --exclude '_ctypes_test*' \
  --exclude lib-dynload "$STDLIB_SRC/" "$APP/python/lib/python$PY_VER/"
mkdir -p "$APP/python/lib/python$PY_VER/lib-dynload"
rsync -a --exclude '_test*.so' --exclude 'xxlimited*' --exclude '_xx*' --exclude '_ctypes_test*' \
  "$DYNLOAD/" "$APP/python/lib/python$PY_VER/lib-dynload/"
ls "$APP/python/lib/python$PY_VER" | head -5; ls "$APP/python/lib/python$PY_VER/lib-dynload" | wc -l
mkdir -p "$APP/app"
cp "$ROOT/python/ytgrab_ios.py" "$APP/app/"

step "Installing yt-dlp and helpers"
"$HOST_PY" -m pip install --quiet --upgrade --no-deps --no-compile --only-binary=:all: \
  --target "$APP/app_packages" yt-dlp yt-dlp-ejs certifi mutagen
rm -rf "$APP/app_packages/bin"
if find "$APP/app_packages" -name '*.so' | grep -q .; then
  echo "error: a package brought a compiled module, which would need its own framework"; exit 1
fi
"$HOST_PY" -c "import sys; sys.path.insert(0, '$APP/app_packages'); import yt_dlp; print('yt-dlp', yt_dlp.version.__version__)"

step "Turning compiled modules into frameworks"
plist_for() {  # $1 = framework dir, $2 = binary name
  cat > "$1/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleExecutable</key><string>$2</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID.$(echo "$2" | tr '_' '-')</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>$2</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>$PY_VER</string>
<key>CFBundleSupportedPlatforms</key><array><string>$PLIST_PLATFORM</string></array>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict></plist>
EOF
}
count=0
while IFS= read -r so; do
  rel="${so#$APP/}"                                  # python/lib/python3.13/lib-dynload/_ssl.cpython-313-iphoneos.so
  modpath="${rel#python/lib/python$PY_VER/lib-dynload/}"
  modpath="${modpath#app_packages/}"
  name=$(echo "$modpath" | cut -d '.' -f 1 | tr '/' '.')  # _ssl
  fw="Frameworks/$name.framework"
  mkdir -p "$APP/$fw"
  plist_for "$APP/$fw" "$name"
  mv "$so" "$APP/$fw/$name"
  install_name_tool -id "@rpath/$name.framework/$name" "$APP/$fw/$name" 2>/dev/null || true
  echo "$fw/$name" > "${so%.so}.fwork"
  echo "${rel%.so}.fwork" > "$APP/$fw/$name.origin"
  count=$((count + 1))
done < <(find "$APP/python" "$APP/app_packages" -name '*.so')
echo "$count modules"

step "Pre-compiling Python files"
"$HOST_PY" -m compileall -q -j 0 --invalidation-mode unchecked-hash \
  "$APP/python/lib/python$PY_VER" "$APP/app" "$APP/app_packages" >/dev/null || true

# ---------------------------------------------------------------- sign + package
step "Signing (ad-hoc; SideStore re-signs on install)"
find "$APP/Frameworks" -name '*.framework' -maxdepth 1 -print0 | \
  xargs -0 -n 20 codesign --force --sign - --timestamp=none
codesign --force --sign - --timestamp=none "$APP"
du -sh "$APP"

if [ "$PLATFORM" = iphoneos ]; then
  step "Packing the IPA"
  rm -rf "$OUT/Payload" "$B/YT-Grab.ipa"
  mkdir -p "$OUT/Payload"
  cp -R "$APP" "$OUT/Payload/"
  (cd "$OUT" && zip -qry -X "$B/YT-Grab.ipa" Payload)
  rm -rf "$OUT/Payload"
  ls -l "$B/YT-Grab.ipa"
fi
echo "BUILD OK"
