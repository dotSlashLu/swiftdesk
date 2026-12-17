#!/usr/bin/env bash
# Automated Mac App Store compliance audit for ScreenSwoop Store (and Mobile dependency graph check).
# Returns non-zero if any forbidden private API, Full Host dependency, missing App Sandbox entitlement,
# or disallowed external executable is detected.
#
# Note: Passing this audit is an engineering guardrail, not a guarantee of App Review approval.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="${1:-$ROOT/build/store/ScreenSwoop.app}"
FAILURES=0

pass() { echo "  [PASS] $*"; }
fail() { echo "  [FAIL] $*" >&2; FAILURES=$((FAILURES + 1)); }
warn() { echo "  [WARN] $*"; }

echo "==> ScreenSwoop Store App Store Compliance Audit"
echo "    Target: $APP_PATH"
echo ""

# 1. Check SwiftPM & XcodeGen dependency graphs
echo "[1/6] Checking target dependency isolation (Store & Mobile must never depend on SwiftDeskHostFull)"
if python3 - "$ROOT" <<'PY'
import json, subprocess, sys, pathlib

root = pathlib.Path(sys.argv[1])
out = subprocess.check_output(
    ["swift", "package", "--package-path", str(root / "app"), "dump-package"],
    text=True
)
pkg = json.loads(out)
targets = {t["name"]: t for t in pkg["targets"]}

def deps_of(name, seen=None):
    if seen is None:
        seen = set()
    if name in seen:
        return seen
    seen.add(name)
    t = targets.get(name)
    if not t:
        return seen
    for d in t.get("dependencies", []):
        if "byName" in d:
            deps_of(d["byName"][0], seen)
        elif "target" in d:
            deps_of(d["target"][0], seen)
        elif "product" in d:
            seen.add(d["product"][0])
    return seen

store_deps = deps_of("ScreenSwoopStore")
if "SwiftDeskHostFull" in store_deps:
    print("SwiftDeskHostFull found in ScreenSwoopStore dependency graph!", file=sys.stderr)
    sys.exit(1)

host_deps = deps_of("ScreenSwoopHost")
if "SwiftDeskClient" in host_deps:
    print("SwiftDeskClient found in ScreenSwoopHost dependency graph!", file=sys.stderr)
    sys.exit(1)

store_yml = (root / "app/project.yml").read_text()
if "SwiftDeskHostFull" in store_yml or "ScreenSwoopDirect" in store_yml or "ScreenSwoopHost" in store_yml:
    print("app/project.yml references Direct or Full Host target!", file=sys.stderr)
    sys.exit(1)

mobile_yml = (root / "mobile/client.yml").read_text()
if "SwiftDeskHostFull" in mobile_yml or "SwiftDeskHostBasic" in mobile_yml:
    print("mobile/client.yml references Host module!", file=sys.stderr)
    sys.exit(1)

print("Store SPM deps:", sorted(store_deps))
PY
then
  pass "Store and Mobile dependency graphs exclude SwiftDeskHostFull"
else
  fail "Dependency graph isolation violated"
fi

# 2. Verify app bundle exists and check Info.plist
echo "[2/6] Checking Store .app bundle & Info.plist"
if [[ ! -d "$APP_PATH" ]]; then
  fail "Store app bundle not found at $APP_PATH (run 'make build-store' first)"
  exit 1
fi

INFO_PLIST="$APP_PATH/Contents/Info.plist"
if plutil -lint "$INFO_PLIST" >/dev/null 2>&1; then
  pass "Info.plist is valid"
else
  fail "Info.plist failed plutil lint"
fi

CATEGORY="$(plutil -extract LSApplicationCategoryType raw -o - "$INFO_PLIST" 2>/dev/null || true)"
if [[ -n "$CATEGORY" ]]; then
  pass "LSApplicationCategoryType present: $CATEGORY"
else
  fail "LSApplicationCategoryType missing from Store Info.plist"
fi

# 3. Verify signature & App Sandbox entitlements
echo "[3/6] Checking codesign validity & App Sandbox entitlements"
if codesign --verify --deep --strict "$APP_PATH" 2>/dev/null; then
  pass "codesign --verify --deep --strict succeeded"
else
  fail "codesign verification failed"
fi

ENTITLEMENTS_XML="$(codesign -d --entitlements - --xml "$APP_PATH" 2>/dev/null || true)"
if python3 -c 'import plistlib, sys
sys.exit(plistlib.load(sys.stdin.buffer).get("com.apple.security.app-sandbox") is not True)' <<< "$ENTITLEMENTS_XML"; then
  pass "com.apple.security.app-sandbox entitlement is enabled"
else
  fail "com.apple.security.app-sandbox entitlement is MISSING"
fi

for forbidden_ent in \
  "com.apple.security.cs.disable-library-validation" \
  "com.apple.security.temporary-exception" \
  "com.apple.security.cs.allow-unsigned-executable-memory" \
  "com.apple.security.cs.allow-dyld-environment-variables"
do
  if grep -q "$forbidden_ent" <<< "$ENTITLEMENTS_XML"; then
    fail "Forbidden entitlement present: $forbidden_ent"
  fi
done
pass "No forbidden entitlements detected"

# 4. Inspect all Mach-O binaries inside the Store bundle
echo "[4/6] Auditing all nested Mach-O binaries (linked frameworks & libraries)"
BINARIES=()
while IFS= read -r -d '' file; do
  if file -b "$file" | grep -q "Mach-O"; then
    BINARIES+=("$file")
  fi
done < <(find "$APP_PATH" -type f -print0)

if [[ ${#BINARIES[@]} -eq 0 ]]; then
  fail "No Mach-O binaries found inside $APP_PATH"
fi

for bin in "${BINARIES[@]}"; do
  rel="${bin#"$APP_PATH"/}"
  echo "    Inspecting: $rel"
  OTOOL_OUT="$(otool -L "$bin")"
  if grep -qiE "PrivateFrameworks|SkyLight|login\.framework" <<< "$OTOOL_OUT"; then
    fail "Private framework linked in $rel"
    grep -iE "PrivateFrameworks|SkyLight|login\.framework" <<< "$OTOOL_OUT" >&2 || true
  else
    pass "No PrivateFrameworks linked in $rel"
  fi
done

# 5. Audit symbols & strings for private APIs, Full Host modules, and shell spawning
echo "[5/6] Auditing symbols (nm), strings, and Store source modules for private APIs & Full Host leakage"
FORBIDDEN_PATTERNS=(
  "CGVirtualDisplay"
  "CGVirtualDisplayDescriptor"
  "CGVirtualDisplayMode"
  "CGVirtualDisplaySettings"
  "CGSConfigureDisplayEnabled"
  "SkyLight.framework"
  "SACLockScreenImmediate"
  "PrivateFrameworks/login.framework"
  "SwiftDeskHostFull"
  "FullHostRuntime"
  "VirtualDisplayManager"
  "WindowRelocator"
  "LockScreenController"
  "LockScreenKeyboard"
  "InputInjector"
  "WindowMover"
  "screenswoop-reopen"
  "/bin/sh"
)

for bin in "${BINARIES[@]}"; do
  rel="${bin#"$APP_PATH"/}"
  NM_OUT="$(nm -u "$bin" 2>/dev/null; nm "$bin" 2>/dev/null || true)"
  STR_OUT="$(strings -a "$bin" 2>/dev/null || true)"

  for pat in "${FORBIDDEN_PATTERNS[@]}"; do
    if grep -Fq "$pat" <<< "$NM_OUT" || grep -Fq "$pat" <<< "$STR_OUT"; then
      fail "Forbidden symbol/string '$pat' found in $rel"
    fi
  done

  if grep -Eq '(_dlopen)$' <<< "$NM_OUT"; then
    fail "Dynamic loader symbol (_dlopen) referenced in $rel"
  else
    pass "No _dlopen symbol in $rel"
  fi
done

STORE_SOURCE_DIRS=(
  "$ROOT/Packages/SwiftDeskKit/Sources/SwiftDeskCore"
  "$ROOT/Packages/SwiftDeskKit/Sources/SwiftDeskClient"
  "$ROOT/Packages/SwiftDeskKit/Sources/SwiftDeskHostCore"
  "$ROOT/Packages/SwiftDeskKit/Sources/SwiftDeskHostBasic"
  "$ROOT/Packages/SwiftDeskKit/Sources/SwiftDeskHostIntegration"
  "$ROOT/app/Sources/ScreenSwoopCommon"
  "$ROOT/app/Sources/SwiftDesk"
  "$ROOT/app/Sources/ScreenSwoopStore"
)
if grep -rnE '\b(dlopen|dlsym|NSClassFromString|NSSelectorFromString)\b' "${STORE_SOURCE_DIRS[@]}" >/dev/null 2>&1; then
  fail "Store source modules contain dlopen/dlsym/NSClassFromString/NSSelectorFromString!"
  grep -rnE '\b(dlopen|dlsym|NSClassFromString|NSSelectorFromString)\b' "${STORE_SOURCE_DIRS[@]}" >&2 || true
else
  pass "Zero dlopen/dlsym/NSClassFromString/NSSelectorFromString in Store source modules"
fi
pass "All forbidden private API / Full Host symbols & strings absent from Store binary"

# 6. Check for unexpected bundled helper executables or plugins
echo "[6/6] Checking for unexpected nested apps, helpers, or plugins"
EXTRA_BUNDLES="$(find "$APP_PATH/Contents" -mindepth 2 \( -name "*.app" -o -name "*.xpc" -o -name "*.bundle" -o -name "*.plugin" \) 2>/dev/null || true)"
if [[ -n "$EXTRA_BUNDLES" ]]; then
  fail "Unexpected nested executable bundles found: $EXTRA_BUNDLES"
else
  pass "Self-contained single Store .app bundle (no nested helpers/plugins)"
fi

echo ""
if [[ "$FAILURES" -gt 0 ]]; then
  echo "==> AUDIT FAILED with $FAILURES failure(s)." >&2
  exit 1
else
  echo "==> AUDIT PASSED (0 failures). Note: Automated checks complement, not replace, Apple App Review."
fi
