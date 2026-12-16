#!/bin/zsh
set -euo pipefail

usage() {
    echo "Usage: ./scripts/build-app.sh [--install] [--install-dir <dir>]"
}

INSTALL_APP=0
INSTALL_DIR="/Applications"

while (( $# > 0 )); do
    case "$1" in
        --install)
            INSTALL_APP=1
            shift
            ;;
        --install-dir)
            if (( $# < 2 )) || [[ -z "$2" ]]; then
                echo "Error: --install-dir requires a non-empty path." >&2
                usage >&2
                exit 1
            fi
            INSTALL_DIR="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
cd "$PROJECT_DIR"

echo "==> Building GmailPushBridge (release)…"
mkdir -p .build/release "$PROJECT_DIR/.build/swift-module-cache"
swiftc -O \
    -disable-sandbox \
    -parse-as-library \
    -target arm64-apple-macosx13.0 \
    -module-cache-path "$PROJECT_DIR/.build/swift-module-cache" \
    Sources/GmailPushBridge/*.swift \
    -o .build/release/GmailPushBridge

APP_NAME="GmailPushBridge"
APP_BUNDLE="$PROJECT_DIR/dist/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp ".build/release/${APP_NAME}" "$MACOS_DIR/${APP_NAME}"
chmod +x "$MACOS_DIR/${APP_NAME}"

ICONSET_DIR="$PROJECT_DIR/.build/AppIcon.iconset"
STAGED_DEST=""
cleanup() {
    rm -rf "$ICONSET_DIR" ${STAGED_DEST:+"$STAGED_DEST"}
}
trap cleanup EXIT

HAS_ICON=0
if [[ -f "$PROJECT_DIR/logo-512.png" ]]; then
    echo "==> Generating AppIcon.icns from logo-512.png…"
    rm -rf "$ICONSET_DIR"
    mkdir -p "$ICONSET_DIR"
    /usr/bin/sips -z 16 16 "$PROJECT_DIR/logo-512.png" --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
    /usr/bin/sips -z 32 32 "$PROJECT_DIR/logo-512.png" --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
    /usr/bin/sips -z 32 32 "$PROJECT_DIR/logo-512.png" --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
    /usr/bin/sips -z 64 64 "$PROJECT_DIR/logo-512.png" --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
    /usr/bin/sips -z 128 128 "$PROJECT_DIR/logo-512.png" --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
    /usr/bin/sips -z 256 256 "$PROJECT_DIR/logo-512.png" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
    /usr/bin/sips -z 256 256 "$PROJECT_DIR/logo-512.png" --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
    /usr/bin/sips -z 512 512 "$PROJECT_DIR/logo-512.png" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
    /usr/bin/sips -z 512 512 "$PROJECT_DIR/logo-512.png" --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
    if ! /usr/bin/iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns" 2>/dev/null; then
        /usr/bin/sips -s format icns "$PROJECT_DIR/logo-512.png" --out "$RESOURCES_DIR/AppIcon.icns" >/dev/null
    fi
    rm -rf "$ICONSET_DIR"
    HAS_ICON=1
else
    echo "Warning: logo-512.png not found; building without AppIcon.icns." >&2
fi

{
    cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>GmailPushBridge</string>
    <key>CFBundleIdentifier</key>
    <string>com.gmailpushbridge.app</string>
    <key>CFBundleName</key>
    <string>Gmail Push Bridge</string>
    <key>CFBundleDisplayName</key>
    <string>Gmail Push Bridge</string>
EOF
    if (( HAS_ICON == 1 )); then
        cat <<'EOF'
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
EOF
    fi
    cat <<'EOF'
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.5.3</string>
    <key>CFBundleVersion</key>
    <string>12</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>Gmail Push Bridge tells Apple Mail to fetch new messages immediately when Gmail reports new mail via IMAP IDLE.</string>
    <key>NSRemindersUsageDescription</key>
    <string>Gmail Push Bridge syncs your Google Tasks into your chosen Apple Reminders list and syncs completed reminders back to Google Tasks.</string>
    <key>NSRemindersFullAccessUsageDescription</key>
    <string>Gmail Push Bridge syncs your Google Tasks into your chosen Apple Reminders list and syncs completed reminders back to Google Tasks.</string>
</dict>
</plist>
EOF
} > "$CONTENTS_DIR/Info.plist"

CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
echo "==> Signing app bundle (identity: ${CODESIGN_IDENTITY})…"
codesign --force --options runtime --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"
codesign --verify --strict --verbose=2 "$APP_BUNDLE"

echo "==> Creating release archive (${APP_NAME}.zip)…"
(cd "$PROJECT_DIR/dist" && rm -f "${APP_NAME}.zip" "${APP_NAME}.zip.sha256" && /usr/bin/ditto -c -k --keepParent "${APP_NAME}.app" "${APP_NAME}.zip" && /usr/bin/shasum -a 256 "${APP_NAME}.zip" > "${APP_NAME}.zip.sha256")

echo "==> Done! App bundle created at: $APP_BUNDLE"
echo "==> Release archive created at: $PROJECT_DIR/dist/${APP_NAME}.zip"
echo "==> Checksum created at: $PROJECT_DIR/dist/${APP_NAME}.zip.sha256"

if (( INSTALL_APP == 1 )); then
    INSTALL_DEST="${INSTALL_DIR%/}/${APP_NAME}.app"
    STAGED_DEST="${INSTALL_DEST}.new.$$"

    mkdir -p "$INSTALL_DIR"

    if [[ "$INSTALL_DEST" == /Applications/* || "$INSTALL_DEST" == "$HOME"/Applications/* ]] && pgrep -x "$APP_NAME" >/dev/null 2>&1; then
        echo "==> Stopping running ${APP_NAME} instance…"
        /usr/bin/osascript -e 'tell application id "com.gmailpushbridge.app" to quit' >/dev/null 2>&1 || true
        for _ in 1 2 3 4 5 6; do
            if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then
                break
            fi
            sleep 0.5
        done
        if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
            pkill -x "$APP_NAME" >/dev/null 2>&1 || true
            sleep 0.5
        fi
    fi

    rm -rf "$STAGED_DEST"
    echo "==> Staging app bundle to ${STAGED_DEST}…"
    /usr/bin/ditto "$APP_BUNDLE" "$STAGED_DEST"
    codesign --verify --strict "$STAGED_DEST"

    rm -rf "$INSTALL_DEST"
    mv "$STAGED_DEST" "$INSTALL_DEST"
    STAGED_DEST=""

    if [[ ! -d "$INSTALL_DEST" || -L "$INSTALL_DEST" ]]; then
        echo "Error: Installed bundle at $INSTALL_DEST is missing or is a symlink." >&2
        exit 1
    fi
    codesign --verify --strict --verbose=2 "$INSTALL_DEST"

    echo "==> Installed app bundle to: $INSTALL_DEST"
    echo "==> Launch 'Gmail Push Bridge' from Applications or Spotlight."
fi
