#!/usr/bin/env bash
# 构建 + 打包成可直接分发的 dmg / zip
set -euo pipefail
cd "$(dirname "$0")"

./build.sh

VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
OUT="dist"
mkdir -p "$OUT"
rm -rf "$OUT/AirDeck.app" "$OUT/AirDeck-$VERSION.dmg" "$OUT/AirDeck-$VERSION.zip"

cp -R AirDeck.app "$OUT/"
ditto -c -k --sequesterRsrc --keepParent "$OUT/AirDeck.app" "$OUT/AirDeck-$VERSION.zip"
hdiutil create -quiet -volname "AirDeck" -srcfolder "$OUT/AirDeck.app" \
  -ov -format UDZO "$OUT/AirDeck-$VERSION.dmg"

cd "$OUT"
shasum -a 256 "AirDeck-$VERSION.dmg" "AirDeck-$VERSION.zip" > SHA256SUMS.txt
echo
echo "已生成："
echo "  $(pwd)/AirDeck-$VERSION.dmg"
echo "  $(pwd)/AirDeck-$VERSION.zip"
