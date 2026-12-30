#!/usr/bin/env bash
# Builds DiskCare.app (menu bar app with the `diskcare` CLI inside) for Apple silicon.
#
# Environment:
#   VERSION        marketing version (default: DiskCareVersion.current)
#   BUILD_NUMBER   CFBundleVersion (default: 1)
#   ARCH           arm64 (default) or x86_64
#   SIGN_IDENTITY  "Developer ID Application: …" to sign with hardened runtime; otherwise the local
#                  "DiskCare Local" identity (scripts/make-local-signing-identity.sh) or ad-hoc
#   OUTPUT_DIR     where DiskCare.app is written (default: .build)
#   SDKROOT        macOS SDK (default: the SDK's own, or with only the Command Line Tools selected, the newest
#                  one whose SwiftUI needs no macro plugin: scripts/swiftui-sdk.sh)
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${VERSION:-$(sed -n 's/.*current = "\(.*\)".*/\1/p' Sources/DiskCareCore/Support/Version.swift)}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
ARCH="${ARCH:-arm64}"
OUTPUT_DIR="${OUTPUT_DIR:-.build}"

# Command Line Tools only: build against an SDK whose SwiftUI needs no macro plugin (scripts/swiftui-sdk.sh).
# Unchanged with Xcode selected or SDKROOT set.
if [[ -z "${SDKROOT:-}" ]]; then
    SDKROOT="$(./scripts/swiftui-sdk.sh)" || { echo "bundle-app.sh: no usable macOS SDK, see above" >&2; exit 1; }
fi
if [[ -n "$SDKROOT" ]]; then
    export SDKROOT
    echo "Using SDK $SDKROOT"
else
    unset SDKROOT
fi

swift build -c release --arch "$ARCH" --product DiskCareApp
swift build -c release --arch "$ARCH" --product diskcare
BIN_DIR="$(swift build -c release --arch "$ARCH" --show-bin-path)"

APP="$OUTPUT_DIR/DiskCare.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/DiskCareApp" "$APP/Contents/MacOS/DiskCare"
cp "$BIN_DIR/diskcare" "$APP/Contents/Resources/diskcare"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>dev.diskcare.app</string>
    <key>CFBundleName</key><string>DiskCare</string>
    <key>CFBundleDisplayName</key><string>DiskCare</string>
    <key>CFBundleExecutable</key><string>DiskCare</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>DiskCare ${VERSION}</string>
</dict>
</plist>
PLIST

LOCAL_IDENTITY="DiskCare Local"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    # Hardened runtime + timestamp are required for notarization. Sign the nested CLI first.
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/diskcare"
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
elif security find-certificate -c "$LOCAL_IDENTITY" >/dev/null 2>&1; then
    # Same identity on every build, so macOS keeps permissions (Full Disk Access) across rebuilds.
    # Self-signed: no timestamp (Apple's server only stamps Apple-issued certificates).
    codesign --force --sign "$LOCAL_IDENTITY" "$APP/Contents/Resources/diskcare"
    codesign --force --sign "$LOCAL_IDENTITY" "$APP"
else
    codesign --force --deep --sign - "$APP" >/dev/null
fi
codesign --verify --deep --strict "$APP"
echo "Built $APP ($VERSION build $BUILD_NUMBER, $ARCH)"
