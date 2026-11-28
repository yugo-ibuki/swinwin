#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
config="${CONFIGURATION:-release}"
swift build -c "$config" --product swinwin
binary_dir=$(swift build -c "$config" --show-bin-path)
app="$PWD/dist/swinwin.app"
mkdir -p "$app/Contents/MacOS"
install -m 755 "$binary_dir/swinwin" "$app/Contents/MacOS/swinwin"
install -m 644 Support/Info.plist "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign "${CODE_SIGN_IDENTITY:--}" "$app"
printf '\nBuilt %s\n' "$app"
