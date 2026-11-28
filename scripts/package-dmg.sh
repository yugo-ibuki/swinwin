#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
./scripts/build-app.sh

app="$PWD/dist/swinwin.app"
/usr/bin/codesign --verify --strict "$app"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")
architectures=$(/usr/bin/lipo -archs "$app/Contents/MacOS/swinwin")
name="swinwin-v${version}-macos-${architectures// /-}.dmg"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/staging"
/usr/bin/ditto "$app" "$work/staging/swinwin.app"
ln -s /Applications "$work/staging/Applications"
/usr/bin/hdiutil create -quiet -volname swinwin -fs HFS+ -format UDZO -srcfolder "$work/staging" "$work/$name"

mkdir -p "$PWD/dist/release"
mv "$work/$name" "$PWD/dist/release/$name"
printf 'Packaged %s\n' "$PWD/dist/release/$name"
