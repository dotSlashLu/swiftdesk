# Shared by the Developer ID build scripts. Resolve the team from the selected
# identity even when the caller supplied a certificate fingerprint.
sign_distribution_app() (
  set -euo pipefail
  entitlements="$(mktemp "$BUILD_DIR/.signing.XXXXXXXX")"
  trap 'rm "$entitlements"' EXIT
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
  team="$(codesign --display --verbose=2 "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
  if [[ ! "$team" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "Cannot resolve Apple signing team for $APP" >&2
    exit 1
  fi
  sed "s/\$(DEVELOPMENT_TEAM)/$team/g" "$1" > "$entitlements"
  codesign --force --sign "$IDENTITY" --options runtime --entitlements "$entitlements" \
    ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} "$APP"
)
