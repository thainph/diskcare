#!/usr/bin/env bash
# Prints the macOS SDK to build DiskCare with when only the Command Line Tools are selected, or nothing.
#
# The Command Line Tools ship no SwiftUI macro plugin (SwiftUIMacros). From the macOS 27 SDK on, SwiftUI's
# @State expands through that plugin, so the default SDK cannot build the app; an older installed SDK can.
# With Xcode selected (it has the plugin), or SDKROOT already set, nothing is printed.
#
# Usage: export SDKROOT="${SDKROOT:-$(./scripts/swiftui-sdk.sh)}"
set -euo pipefail

[[ -n "${SDKROOT:-}" ]] && exit 0
developer="$(xcode-select -p 2>/dev/null || true)"
[[ "$developer" == *CommandLineTools* ]] || exit 0
compgen -G "$developer/usr/lib/swift/host/plugins/libSwiftUIMacros*" >/dev/null && exit 0

# Newest real SDK first (MacOSX27.sdk and MacOSX.sdk are symlinks to versioned ones).
for sdk in $(ls -d "$developer"/SDKs/MacOSX[0-9]*.sdk 2>/dev/null | sort -V -r); do
    [[ -L "$sdk" ]] && continue
    interface="$(find "$sdk/System/Library/Frameworks/SwiftUICore.framework" -name 'arm64e-apple-macos.swiftinterface' 2>/dev/null | head -1)"
    if [[ -n "$interface" ]] && ! grep -q '"StateMacro"' "$interface"; then
        echo "$sdk"
        exit 0
    fi
done
echo "warning: no installed Command Line Tools SDK builds SwiftUI without its macro plugin" >&2
