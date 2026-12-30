#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-$PWD/build}"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
app="$out/AI Desk.app"
if [[ -e "$app" || -L "$app" ]]; then
    echo "输出位置已有 AI Desk.app，请指定新的构建目录。" >&2
    exit 1
fi
tmp="$(mktemp -d "$out/.aidesk-build-XXXXXXXX")"
bundle="$tmp/AI Desk.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp Resources/Info.plist "$bundle/Contents/Info.plist"
cp Resources/Home.html "$bundle/Contents/Resources/"
arch="${AI_DESK_ARCH:-$(uname -m)}"
case "$arch" in
    arm64) goarch=arm64 ;;
    x86_64) goarch=amd64 ;;
    *) echo "Unsupported macOS architecture." >&2; exit 1 ;;
esac
helper="$bundle/Contents/MacOS/ai-desk-chrome"
(cd .. && CGO_ENABLED=0 GOOS=darwin GOARCH="$goarch" go build -trimpath -buildvcs=false -ldflags="-s -w" -o "$helper" .)
/usr/bin/codesign --force --sign - --identifier local.aidesk.chrome "$helper"
/usr/bin/plutil -lint "$bundle/Contents/Info.plist"
xcrun swift Scripts/icon.swift "$tmp/Desk.iconset"
/usr/bin/iconutil -c icns "$tmp/Desk.iconset" -o "$bundle/Contents/Resources/Desk.icns"
opt=-O
if [[ "${AI_DESK_DEBUG:-}" == 1 ]]; then opt=-Onone; fi
xcrun swiftc -parse-as-library -module-name AIDesk -swift-version 5 -target "$arch-apple-macosx14.0" \
    "$opt" -whole-module-optimization -framework AppKit -framework SwiftUI -framework WebKit \
    -framework ApplicationServices Sources/*.swift -o "$bundle/Contents/MacOS/AIDesk"
/usr/bin/codesign --force --sign - --identifier local.aidesk.mac "$bundle"
/usr/bin/codesign --verify --strict --deep "$bundle"
mv "$bundle" "$app"
find "$tmp/Desk.iconset" -type f -name '*.png' -delete
rmdir "$tmp/Desk.iconset" "$tmp"
echo "$app"
