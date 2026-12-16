#!/usr/bin/env bash
# Resets ScreenSwoop UI state (and optionally macOS privacy grants) so you can
# test the brand-new user onboarding and guided host setup flow locally.
#
# Usage:
#   scripts/reset-fresh-user.sh                    # Backup defaults, reset UI + permissions, open app
#   scripts/reset-fresh-user.sh --keep-permissions # Reset UI state only (keep TCC permissions)
#   scripts/reset-fresh-user.sh --restore          # Restore previously backed-up UI defaults
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUNDLE_ID="xyz.pan1c.remote"
BACKUP_PATH="${TMPDIR:-/tmp}/screenswoop-defaults-backup.plist"
APP_PATH="$ROOT/build/ScreenSwoop.app"

MODE="reset"
RESET_PERMISSIONS=1

for arg in "$@"; do
  case "$arg" in
    --keep-permissions) RESET_PERMISSIONS=0 ;;
    --restore) MODE="restore" ;;
    -h|--help)
      sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

quit_screenswoop() {
  osascript -e 'tell application id "xyz.pan1c.remote" to quit' >/dev/null 2>&1 || true
  sleep 0.5
  pkill -x ScreenSwoop >/dev/null 2>&1 || true
}

if [[ "$MODE" == "restore" ]]; then
  if [[ ! -f "$BACKUP_PATH" ]]; then
    echo "No backup found at $BACKUP_PATH" >&2
    exit 1
  fi
  quit_screenswoop
  defaults import "$BUNDLE_ID" "$BACKUP_PATH"
  echo "Restored defaults from $BACKUP_PATH"
  exit 0
fi

echo "==> Stopping ScreenSwoop"
quit_screenswoop

echo "==> Backing up current defaults to $BACKUP_PATH"
defaults export "$BUNDLE_ID" "$BACKUP_PATH" >/dev/null 2>&1 || true

echo "==> Clearing onboarding & saved host state ($BUNDLE_ID)"
for key in \
  onboardingCompleted \
  savedHosts.v1 \
  peerID \
  homePage \
  hostSetup.expanded \
  hostSetup.pending
do
  defaults delete "$BUNDLE_ID" "$key" >/dev/null 2>&1 || true
done

if [[ "$RESET_PERMISSIONS" -eq 1 ]]; then
  echo "==> Resetting macOS Screen Recording & Accessibility grants for $BUNDLE_ID"
  tccutil reset ScreenCapture "$BUNDLE_ID" >/dev/null 2>&1 || true
  tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
  tccutil reset PostEvent "$BUNDLE_ID" >/dev/null 2>&1 || true
fi

if [[ -d "$APP_PATH" ]]; then
  echo "==> Launching $APP_PATH"
  open "$APP_PATH"
else
  echo "Done. Build first with 'make build' then open build/ScreenSwoop.app."
fi

echo "Tip: run 'scripts/reset-fresh-user.sh --restore' to restore your previous saved Macs & UI defaults."
