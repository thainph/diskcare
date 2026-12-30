#!/usr/bin/env bash
# Prints the macOS SDK to build DiskCare with when only the Command Line Tools are selected, or nothing.
#
# The Command Line Tools ship no SwiftUI macro plugin (SwiftUIMacros). From the macOS 27 SDK on, SwiftUI's
# @State expands through that plugin, so the default SDK cannot build the app; an older installed SDK can.
# With Xcode selected (it has the plugin), or SDKROOT already set, nothing is printed. Fails (exit 1) when
# only the Command Line Tools are selected and no installed SDK works.
#
# Usage: export SDKROOT="${SDKROOT:-$(./scripts/swiftui-sdk.sh)}"
set -euo pipefail

[[ -n "${SDKROOT:-}" ]] && exit 0
developer="$(xcode-select -p 2>/dev/null || true)"
[[ "$developer" == *CommandLineTools* ]] || exit 0
compgen -G "$developer/usr/lib/swift/host/plugins/libSwiftUIMacros*" >/dev/null && exit 0

# Newest real SDK first (MacOSX27.sdk and MacOSX.sdk are symlinks to versioned ones). No pipes into head:
# under pipefail an early-closing reader could end the script silently.
shopt -s nullglob
sdks=("$developer"/SDKs/MacOSX[0-9]*.sdk)
while IFS= read -r sdk; do
    [[ -n "$sdk" && ! -L "$sdk" ]] || continue
    interface="$(find "$sdk/System/Library/Frameworks/SwiftUICore.framework" -name 'arm64e-apple-macos.swiftinterface' -print -quit 2>/dev/null || true)"
    if [[ -n "$interface" ]] && ! grep -q '"StateMacro"' "$interface"; then
        echo "$sdk"
        exit 0
    fi
done < <(printf '%s\n' "${sdks[@]}" | sort -V -r)

echo "error: only the Command Line Tools are selected and none of their SDKs builds SwiftUI without its macro" >&2
echo "plugin (needs one older than macOS 27). Install such an SDK or Xcode, or set SDKROOT." >&2
exit 1
