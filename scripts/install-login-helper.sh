#!/usr/bin/env bash
# Install a session agent. Does not lock, unlock, restart, or inject any input.
# Usage: sudo scripts/install-login-helper.sh [path/to/SwiftDesk.app]
#        scripts/install-login-helper.sh --print-plist
#        scripts/install-login-helper.sh --check
set -euo pipefail
LABEL="com.swiftdesk.loginhelper"
PLIST="/Library/LaunchAgents/$LABEL.plist"
HELPER="/Library/PrivilegedHelperTools/$LABEL"

print_plist() {
cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$HELPER</string><string>--login-helper</string></array>
  <key>LimitLoadToSessionType</key><array><string>LoginWindow</string><string>Aqua</string></array>
  <key>AssociatedBundleIdentifiers</key><array><string>com.swiftdesk.app</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>Umask</key><integer>63</integer>
</dict></plist>
PLIST
}
case "${1:-}" in
  --print-plist) print_plist; exit 0 ;;
  --check) exec "$HELPER" --login-helper-diagnose ;;
  --help|-h)
    echo "sudo $0 [path/to/SwiftDesk.app]"
    echo "$0 --check          # read-only; does not type or change lock state"
    echo "$0 --print-plist    # preview launchd configuration"
    exit 0 ;;
esac
if [[ "$(id -u)" != 0 ]]; then
  echo "Run with sudo: sudo $0 [path/to/SwiftDesk.app]" >&2
  exit 1
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:-$ROOT/build/SwiftDesk.app}"
if [[ ! -x "$APP/Contents/MacOS/swiftdesk-core" && -z "${1:-}" ]]; then
  APP="/Applications/SwiftDesk.app"
fi
CORE="$APP/Contents/MacOS/swiftdesk-core"
[[ -x "$CORE" ]] || { echo "Build SwiftDesk first; missing $CORE" >&2; exit 1; }
/usr/bin/codesign --verify --strict "$CORE"

# Never launch root code from the user-writable development build directory.
# Preserve the core's signature; the helper and clients authenticate each other
# using its designated requirement. Ad-hoc rebuilds require reinstallation.
/usr/bin/install -d -o root -g wheel -m 0755 /Library/PrivilegedHelperTools
STAGED="$(/usr/bin/mktemp /Library/PrivilegedHelperTools/.swiftdesk-input.XXXXXX)"
PLIST_STAGE="$(/usr/bin/mktemp /Library/LaunchAgents/.swiftdesk-input.XXXXXX)"
trap 'rm -f "$STAGED" "$PLIST_STAGE"' EXIT
/usr/bin/install -o root -g wheel -m 0755 "$CORE" "$STAGED"
/usr/bin/codesign --verify --strict "$STAGED"
print_plist > "$PLIST_STAGE"
/usr/bin/plutil -lint "$PLIST_STAGE"
/usr/sbin/chown root:wheel "$PLIST_STAGE"
/bin/chmod 0644 "$PLIST_STAGE"
/bin/mv -f "$STAGED" "$HELPER"
/bin/mv -f "$PLIST_STAGE" "$PLIST"

# Refresh every live Aqua domain; future login sessions load /Library/LaunchAgents.
# Reading /dev/console alone misses users retained by fast user switching.
loaded=0
UIDS="$(/usr/bin/who | /usr/bin/awk '{print $1}' | /usr/bin/sort -u | while IFS= read -r user; do
  /usr/bin/id -u "$user" 2>/dev/null || true
done)"
CONSOLE_UID="$(/usr/bin/stat -f %u /dev/console)"
UIDS="$(printf '%s\n%s\n' "$UIDS" "$CONSOLE_UID" | /usr/bin/sort -nu)"
for target_uid in $UIDS; do
  [[ "$target_uid" =~ ^[0-9]+$ ]] || continue
  [[ "$target_uid" != 0 ]] || continue
  if /bin/launchctl print "gui/$target_uid" >/dev/null 2>&1; then
    /bin/launchctl bootout "gui/$target_uid/$LABEL" >/dev/null 2>&1 || true
    /bin/launchctl enable "gui/$target_uid/$LABEL"
    /bin/launchctl bootstrap "gui/$target_uid" "$PLIST"
    /bin/launchctl kickstart "gui/$target_uid/$LABEL"
    loaded=$((loaded + 1))
    echo "Loaded gui/$target_uid/$LABEL"
  fi
done

# LoginWindow has a login/<audit session> domain, not an ordinary gui/0 domain.
ASID="$(/bin/launchctl print user/0 2>/dev/null | /usr/bin/awk '/^[[:space:]]*asid = [0-9]+/{print $3; exit}' || true)"
if [[ "$ASID" =~ ^[0-9]+$ ]] && /bin/launchctl print "login/$ASID" >/dev/null 2>&1; then
  /bin/launchctl bootout "login/$ASID/$LABEL" >/dev/null 2>&1 || true
  /bin/launchctl enable "login/$ASID/$LABEL"
  /bin/launchctl bootstrap "login/$ASID" "$PLIST"
  /bin/launchctl kickstart "login/$ASID/$LABEL"
  loaded=$((loaded + 1))
  echo "Loaded login/$ASID/$LABEL"
elif [[ "$CONSOLE_UID" == 0 ]]; then
  # Compatibility path when launchd does not expose user/0's ASID.
  /bin/launchctl load -w -S LoginWindow "$PLIST"
  loaded=$((loaded + 1))
fi
[[ "$loaded" -gt 0 ]] || { echo "Installed, but no live GUI session was found. It will load at next login." >&2; exit 1; }
echo "Installed $HELPER"
echo "Check without sudo: $0 --check"
echo "If post_event_access is false, grant Accessibility to $HELPER in System Settings."
echo "No keyboard events were sent; lock state was not changed."
