#!/bin/sh
# Builds "ShotGrid Dashboard.app" into build/ from the Swift package.
set -e
cd "$(dirname "$0")"
# --dev: a quick debug build for test stills (SGD_TEST), about 4-25 s instead of
# ~50: only changed files recompile. It goes to build/dev, so it never replaces
# the optimized app you use, and it has no sgdash links, so links never reach it.
# It keeps the app's bundle id: Screen Recording (the stills) is granted per id.
# --lite: the app for other artists, with nothing Houdini in it (compiled with
# NO_HOUDINI, Build.swift). Its own name, bundle id, build cache and build/lite folder,
# so it never replaces yours; no sgdash links (your app owns them). With --dev too:
# a debug lite build in build/dev for the test stills.
CONFIG=release
NAME="ShotGrid Dashboard"
BUNDLE_ID=com.kingtacos.shotgrid-dashboard
DEST="build/$NAME.app"
LITE=
for arg in "$@"; do
    case "$arg" in
        --dev) CONFIG=debug ;;
        --lite) LITE=1 ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done
if [ -n "$LITE" ]; then
    NAME="ShotGrid Dashboard Lite"
    DEST="build/lite/$NAME.app"
    # The dev lite build keeps the id too: Screen Recording for the stills is per id.
    [ "$CONFIG" = release ] && BUNDLE_ID=com.kingtacos.shotgrid-dashboard-lite
fi
if [ "$CONFIG" = debug ]; then
    NAME="$NAME Dev"
    DEST="build/dev/$NAME.app"
fi
if [ -n "$LITE" ]; then
    swift build -c "$CONFIG" --scratch-path .build-lite -Xswiftc -DNO_HOUDINI
    BIN=".build-lite/$CONFIG/ShotGridDashboard"
else
    swift build -c "$CONFIG"
    BIN=".build/$CONFIG/ShotGridDashboard"
fi
# Assemble and sign outside ~/Documents: its file-provider sync adds extended
# attributes that codesign rejects. The signed bundle is copied in at the end.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/$NAME.app"
mkdir -p "$APP/Contents/MacOS"
cp -X "$BIN" "$APP/Contents/MacOS/"
if [ ! -f icon/AppIcon.icns ]; then
    swift icon/make_icon.swift icon && iconutil -c icns icon/AppIcon.iconset -o icon/AppIcon.icns
fi
mkdir -p "$APP/Contents/Resources"
cp -X icon/AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>ShotGridDashboard</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
$([ "$CONFIG" = release ] && [ -z "$LITE" ] && cat <<'URLS'
    <key>CFBundleURLTypes</key><array><dict>
      <key>CFBundleURLName</key><string>Shot links</string>
      <key>CFBundleURLSchemes</key><array><string>sgdash</string></array>
    </dict></array>
URLS
)
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
# Sign only the app bundle itself (no --deep), so anything nested keeps its own
# signature. A fixed identifier and an identifier-only designated requirement
# keep the app's identity stable across rebuilds, so macOS doesn't re-ask for
# permissions every build (an ad-hoc default is pinned to the build's cdhash).
xattr -cr "$APP"  # extended attributes would make the signature invalid
codesign --force --sign - --identifier "$BUNDLE_ID" \
    --requirements "=designated => identifier \"$BUNDLE_ID\"" "$APP"
codesign --verify --strict "$APP"
mkdir -p "$(dirname "$DEST")"
rm -rf "$DEST"
ditto "$APP" "$DEST"
rm -rf "$STAGE"
echo "Built $DEST"
