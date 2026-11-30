#!/usr/bin/env bash
set -euo pipefail

app=/Applications/swinwin.app
bundle=${1:-com.openai.codex}
[[ -x "$app/Contents/MacOS/swinwin" ]] || { echo 'Install swinwin first.' >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Launch the installed app with its existing Accessibility permission and opt-in smoke flag.
for pid in $(pgrep -x swinwin || true); do
  executable=$(ps -p "$pid" -o comm=) || continue
  if [[ "$executable" != "$app/Contents/MacOS/swinwin" ]]; then
    echo 'Quit the other swinwin copy before running this test.' >&2
    exit 1
  fi
  kill -TERM "$pid"
done
for ((attempt = 0; attempt < 50; attempt++)); do
  pgrep -x swinwin >/dev/null || break
  sleep .1
done
if pgrep -x swinwin >/dev/null; then
  echo 'swinwin did not quit.' >&2
  exit 1
fi

open -a "$app" --args --smoke-test-same-app "$bundle" "$work/result"
for ((attempt = 0; attempt < 100; attempt++)); do
  if [[ -s "$work/result" ]]; then
    IFS= read -r -d '' result < "$work/result" || true
    printf '%s\n' "$result"
    case "$result" in
      PASS:*) exit 0 ;;
      SKIP:*) exit 2 ;;
      *) exit 1 ;;
    esac
  fi
  sleep .1
done
echo 'FAIL: no result from the installed app (is it a build with smoke-test support?)' >&2
exit 1
