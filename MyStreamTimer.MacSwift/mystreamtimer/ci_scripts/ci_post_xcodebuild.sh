#!/bin/bash
set -euo pipefail

if [[ "${CI_XCODEBUILD_ACTION:-}" != "archive" || "${CI_XCODEBUILD_EXIT_CODE:-}" != "0" ]]; then
  exit 0
fi

: "${SENTRY_AUTH_TOKEN:?Set SENTRY_AUTH_TOKEN in the Xcode Cloud workflow.}"
: "${CI_ARCHIVE_PATH:?Xcode Cloud did not provide the completed archive path.}"
dsym="$CI_ARCHIVE_PATH/dSYMs/My Stream Timer.app.dSYM"
if [[ ! -s "$dsym/Contents/Resources/DWARF/My Stream Timer" ]]; then
  echo "The completed archive is missing the My Stream Timer dSYM." >&2
  exit 1
fi

cli="$(mktemp)"
trap 'rm -f "$cli"' EXIT
curl -fsSL --retry 3 -o "$cli" \
  https://github.com/getsentry/sentry-cli/releases/download/3.8.2/sentry-cli-Darwin-universal
printf '%s  %s\n' '2d1b118fa46960ba5e8e0cca9a6e197366905776a0ddc5a89c7d05a3908b77db' "$cli" \
  | shasum -a 256 -c -
chmod +x "$cli"
"$cli" debug-files upload --org refractored-llc --project mystreamtimer-mac --type dsym --wait-for 300 "$dsym"
