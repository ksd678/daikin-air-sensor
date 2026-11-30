#!/bin/bash
# 构建 AirDeck.app
set -e
cd "$(dirname "$0")"
APP=AirDeck.app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "编译中…"
swiftc -O -parse-as-library main.swift \
    -sdk /Library/Developer/CommandLineTools/SDKs/MacOSX14.5.sdk \
    -target arm64-apple-macos14.0 \
    -o "$APP/Contents/MacOS/AirDeck" \
    -framework SwiftUI -framework AppKit -framework Network -lsqlite3

cp Info.plist "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "构建完成：$(pwd)/$APP"
