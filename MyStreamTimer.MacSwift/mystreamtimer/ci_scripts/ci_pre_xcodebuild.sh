#!/bin/bash
set -euo pipefail

if [[ -n "${SENTRY_DSN:-}" ]]; then
  if [[ -n "${CI_PROJECT_FILE_PATH:-}" ]]; then
    project_dir="$(dirname "$CI_PROJECT_FILE_PATH")"
  else
    project_dir="$(dirname "$0")/.."
  fi
  /usr/bin/plutil -replace SentryDSN -string "$SENTRY_DSN" "$project_dir/Info.plist"
fi
