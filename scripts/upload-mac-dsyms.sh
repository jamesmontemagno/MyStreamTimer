#!/bin/bash
# Uploads macOS dSYMs to Sentry so crash reports show function names and line numbers.
# Usage: scripts/upload-mac-dsyms.sh [path/to/App.xcarchive | path/to/dSYMs]
# With no argument, uploads the newest My Stream Timer archive. Authenticates with
# SENTRY_AUTH_TOKEN when set, otherwise with the logged-in Sentry CLI (`sentry auth login`).
set -euo pipefail

target="${1:-}"
if [ -z "$target" ]; then
  target=$(ls -td "$HOME"/Library/Developer/Xcode/Archives/*/mystreamtimer*.xcarchive \
    "$HOME"/Library/Developer/Xcode/Archives/*/My\ Stream\ Timer*.xcarchive 2>/dev/null | head -1 || true)
fi
if [ -z "$target" ] || [ ! -e "$target" ]; then
  echo "No archive or dSYM folder found. Pass the .xcarchive path." >&2
  exit 1
fi
[ -d "$target/dSYMs" ] && target="$target/dSYMs"

sentry_cli=$(command -v sentry || true)
[ -z "$sentry_cli" ] && [ -x "$HOME/.local/bin/sentry" ] && sentry_cli="$HOME/.local/bin/sentry"
if [ -z "$sentry_cli" ]; then
  echo "Sentry CLI not found. Install it: curl -fsSL https://cli.sentry.dev/install | bash" >&2
  exit 1
fi

"$sentry_cli" debug-file upload refractored-llc/mystreamtimer-mac "$target" --type dsym
