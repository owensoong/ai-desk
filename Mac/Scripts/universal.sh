#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-$PWD/build}"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
dest="$out/AI Desk.app"
if [[ -e "$dest" || -L "$dest" ]]; then
  echo "Choose a new output directory." >&2
  exit 1
fi
tmp="$(mktemp -d "$out/.universal-XXXXXXXX")"
for a in arm64 x86_64; do
  AI_DESK_ARCH="$a" Scripts/build.sh "$tmp/$a"
done
app="$tmp/AI Desk.app"
mkdir -p "$app/Contents/MacOS"
cp -R "$tmp/arm64/AI Desk.app/Contents/Resources" "$app/Contents/"
cp Resources/Info.plist "$app/Contents/"
for f in AIDesk ai-desk-chrome; do
  lipo -create "$tmp/arm64/AI Desk.app/Contents/MacOS/$f" "$tmp/x86_64/AI Desk.app/Contents/MacOS/$f" -output "$app/Contents/MacOS/$f"
  arches="$(lipo -archs "$app/Contents/MacOS/$f")"
  [[ " $arches " == *" x86_64 "* && " $arches " == *" arm64 "* ]]
done
codesign --force --sign - --identifier local.aidesk.chrome "$app/Contents/MacOS/ai-desk-chrome"
codesign --force --sign - --identifier local.aidesk.mac "$app"
codesign --verify --strict --deep "$app"
mv "$app" "$dest"
# Keep the thin builds for tests. The packaging script only ships the universal app.
echo "$dest"
