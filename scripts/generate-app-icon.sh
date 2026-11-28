#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
command -v rsvg-convert >/dev/null || { printf 'Install librsvg to regenerate the app icon.\n' >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
iconset="$work/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
  rsvg-convert -w "$size" -h "$size" -o "$iconset/icon_${size}x${size}.png" Support/AppIcon.svg
  rsvg-convert -w "$((size * 2))" -h "$((size * 2))" -o "$iconset/icon_${size}x${size}@2x.png" Support/AppIcon.svg
done
/usr/bin/iconutil --convert icns --output "$work/AppIcon.icns" "$iconset"
cp "$work/AppIcon.icns" Support/AppIcon.icns
