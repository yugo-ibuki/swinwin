#!/usr/bin/env bash
set -euo pipefail

install_app=false
repair_accessibility=false
repair_screen_recording=false
usage() { printf 'Usage: %s [--install [--repair-accessibility] [--repair-screen-recording]]\n' "$0" >&2; }
for arg in "$@"; do
  case "$arg" in
    --install) install_app=true ;;
    --repair-accessibility) repair_accessibility=true ;;
    --repair-screen-recording) repair_screen_recording=true ;;
    *) usage; exit 2 ;;
  esac
done
if ! $install_app && { $repair_accessibility || $repair_screen_recording; }; then usage; exit 2; fi

cd "$(dirname "$0")/.."
config="${CONFIGURATION:-release}"
swift build -c "$config" --product swinwin
binary_dir=$(swift build -c "$config" --show-bin-path)
app="$PWD/dist/swinwin.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$binary_dir/swinwin" "$app/Contents/MacOS/swinwin"
install -m 644 Support/Info.plist "$app/Contents/Info.plist"
install -m 644 Support/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
/usr/bin/codesign --force --sign "${CODE_SIGN_IDENTITY:--}" "$app"
printf '\nBuilt %s\n' "$app"

if ! $install_app; then exit 0; fi

installed=/Applications/swinwin.app
staging=$(mktemp -d /Applications/.swinwin-update.XXXXXXXX)
cleanup() {
  if [[ -e "$staging/previous.app" && ! -e "$installed" ]]; then
    mv "$staging/previous.app" "$installed" || {
      printf 'Could not restore the previous app. It is at %s/previous.app\n' "$staging" >&2
      return 1
    }
  fi
  rm -rf "$staging"
}
trap cleanup EXIT
/usr/bin/ditto "$app" "$staging/swinwin.app"
/usr/bin/codesign --verify --strict "$staging/swinwin.app"

is_updatable_copy() {
  local executable
  executable=$(/bin/ps -p "$1" -o comm=) || return 1
  [[ "$executable" == "$installed/Contents/MacOS/swinwin" || "$executable" == "$app/Contents/MacOS/swinwin" ]]
}
for pid in $(/usr/bin/pgrep -x swinwin || true); do
  if ! is_updatable_copy "$pid"; then continue; fi
  kill -TERM "$pid" 2>/dev/null || true
  for ((attempt = 0; attempt < 50; attempt++)); do
    if ! is_updatable_copy "$pid"; then break; fi
    sleep 0.1
  done
  if is_updatable_copy "$pid"; then
    printf 'swinwin (PID %s) did not quit. Quit it and try again.\n' "$pid" >&2
    exit 1
  fi
done

if [[ -e "$installed" ]]; then mv "$installed" "$staging/previous.app"; fi
mv "$staging/swinwin.app" "$installed"
set --
reset_failed=false
if $repair_accessibility || $repair_screen_recording; then
  bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$installed/Contents/Info.plist")
  if $repair_accessibility; then
    if /usr/bin/tccutil reset Accessibility "$bundle_id"; then
      set -- "$@" --request-accessibility
    else
      printf 'Could not reset Accessibility for %s.\n' "$bundle_id" >&2
      reset_failed=true
    fi
  fi
  if $repair_screen_recording; then
    if /usr/bin/tccutil reset ScreenCapture "$bundle_id"; then
      set -- "$@" --request-screen-recording
    else
      printf 'Could not reset ScreenCapture for %s.\n' "$bundle_id" >&2
      reset_failed=true
    fi
  fi
fi
if (( $# )); then
  /usr/bin/open "$installed" --args "$@"
else
  /usr/bin/open "$installed"
fi
printf 'Installed and opened %s\n' "$installed"
if $reset_failed; then exit 1; fi
