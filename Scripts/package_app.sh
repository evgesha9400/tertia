#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${TERTIA_DIST_APP:-$ROOT/dist/Tertia.app}"
# One packaging run per destination at a time: build, stage, sign, and publish all happen under the lock next to the
# destination (dist/.Tertia.app.lock by default; a private TERTIA_DIST_APP gets its own), taken in this shell (no
# environment flag can skip it) and released when the script exits.
APP_DIR="$(dirname "$APP")" APP_NAME="$(basename "$APP")"
mkdir -p "$APP_DIR"
exec 9>"$APP_DIR/.$APP_NAME.lock"
python3 -I "$ROOT/Scripts/publish.py" lock-fd --timeout "${TERTIA_LOCK_TIMEOUT:-90}" 9
# Build into a per-run directory removed on exit (TERTIA_BUILD_DIR, shared with `make build`, is never used), so
# overlapping `make build`, `make package`, and `make test` runs never overwrite each other's intermediates. Only
# Scripts/test.sh passes TERTIA_PACKAGE_BUILD_DIR, its own private per-run directory.
OWN_BUILD=""
if [ -n "${TERTIA_PACKAGE_BUILD_DIR:-}" ]; then BUILD_OUT="$TERTIA_PACKAGE_BUILD_DIR"; else BUILD_OUT="$ROOT/.build/pkg.$$"; OWN_BUILD="$BUILD_OUT"; fi

# A run killed by SIGKILL skips its EXIT trap: remove the staging bundles of this destination (safe under its lock) and
# the per-run build directories whose owning process (the numeric suffix) is gone.
python3 -I "$ROOT/Scripts/publish.py" remove-dead "$APP_DIR/.$APP_NAME.stage."*
if [ -n "$OWN_BUILD" ]; then python3 -I "$ROOT/Scripts/publish.py" remove-dead "$ROOT/.build/pkg."*; fi

# Assemble, sign, and verify a staging bundle next to the destination; only a verified bundle replaces it.
STAGE_APP="$APP_DIR/.$APP_NAME.stage.$$"
ICONSET_DIR="$BUILD_OUT/AppIcon.$$.iconset"
APP_ENT="$BUILD_OUT/app.$$.entitlements"
WIDGET_ENT="$BUILD_OUT/widget.$$.entitlements"
WIDGET_APPEX="$STAGE_APP/Contents/PlugIns/TertiaWidget.appex"
LOGIN_KEYCHAIN="${TERTIA_KEYCHAIN_PATH:-$HOME/Library/Keychains/login.keychain-db}"
if [ -z "${SIGN_IDENTITY:-}" ]; then
  APPLE_IDENTITY="$(/usr/bin/security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null \
    | /usr/bin/sed -En 's/.*"((Developer ID Application|Apple Development): [^"]*)".*/\1/p' | /usr/bin/head -n 1)"
  SIGN_IDENTITY="${APPLE_IDENTITY:--}"
fi
trap 'rm -rf "$STAGE_APP" "$ICONSET_DIR" "$APP_ENT" "$WIDGET_ENT" ${OWN_BUILD:+"$OWN_BUILD"}' EXIT

TERTIA_BUILD_DIR="$BUILD_OUT" "$ROOT/Scripts/build.sh"

echo "==> Assembling $STAGE_APP"
rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Helpers" "$STAGE_APP/Contents/Resources" "$WIDGET_APPEX/Contents/MacOS"

cp "$BUILD_OUT/TertiaApp" "$STAGE_APP/Contents/MacOS/Tertia"
ln -s ../MacOS/Tertia "$STAGE_APP/Contents/Helpers/tertia"
cp "$BUILD_OUT/TertiaWidget" "$WIDGET_APPEX/Contents/MacOS/TertiaWidget"

cp "$ROOT/Packaging/App-Info.plist" "$STAGE_APP/Contents/Info.plist"
cp "$ROOT/Packaging/Widget-Info.plist" "$WIDGET_APPEX/Contents/Info.plist"
cp "$ROOT/LICENSE" "$STAGE_APP/Contents/Resources/LICENSE"

# Generate AppIcon.icns from Tertia's native vector trefoil knot mark (per-run iconset, removed on exit)
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"
"$BUILD_OUT/TertiaApp" render-icon --out "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$STAGE_APP/Contents/Resources/AppIcon.icns"

# Host carries only the non-restricted Hardened Runtime calendar entitlement (zero App Groups or Keychain Groups), and
# the widget stays sandboxed (network only), so ad-hoc and Developer ID builds share one layout and amfid permits launch.
cat > "$APP_ENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.personal-information.calendars</key>
    <true/>
</dict>
</plist>
EOF

cat > "$WIDGET_ENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <true/>
    <key>com.apple.security.network.client</key>
    <true/>
</dict>
</plist>
EOF

# Both staged executables must be exactly the binaries this run built (checked before signing rewrites them).
cmp -s "$BUILD_OUT/TertiaApp" "$STAGE_APP/Contents/MacOS/Tertia" || { echo "error: staged executable differs from $BUILD_OUT/TertiaApp" >&2; exit 1; }
cmp -s "$BUILD_OUT/TertiaWidget" "$WIDGET_APPEX/Contents/MacOS/TertiaWidget" || { echo "error: staged widget differs from $BUILD_OUT/TertiaWidget" >&2; exit 1; }

echo "==> Signing inside-out (identity: $SIGN_IDENTITY)"
codesign --force --options runtime --entitlements "$WIDGET_ENT" --sign "$SIGN_IDENTITY" "$WIDGET_APPEX"
codesign --force --options runtime --entitlements "$APP_ENT" --sign "$SIGN_IDENTITY" "$STAGE_APP"

xattr -cr "$STAGE_APP"
codesign --verify --deep --strict --verbose=2 "$STAGE_APP"

# Atomic swap (renamex_np RENAME_SWAP): dist/Tertia.app is never missing, and a failed swap leaves it untouched.
python3 -I "$ROOT/Scripts/publish.py" swap "$STAGE_APP" "$APP"
echo "Packaged and verified: $APP"
