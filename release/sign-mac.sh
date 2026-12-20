#!/usr/bin/env bash
# Signs a Unity macOS player with a Developer ID certificate and the hardened runtime, inside out
# (nested libraries first, then the app). Used by the public Publish workflow; also runs on a Mac
# whose login keychain holds the certificate:
#   tools/public-repo/release/sign-mac.sh path/to/BuryTheSwarm.app "Developer ID Application: Name (TEAMID)" [keychain]
set -euo pipefail

app=${1:?app path}
identity=${2:?signing identity}
keychain=${3:-}
entitlements="$(cd "$(dirname "$0")" && pwd)/BuryTheSwarm.entitlements"

flags=(--force --timestamp --options runtime --sign "$identity")
[ -n "$keychain" ] && flags+=(--keychain "$keychain")

# A build made on Linux arrives through tar, so restore the executable bit and drop quarantine flags.
chmod +x "$app"/Contents/MacOS/*
xattr -cr "$app"

# Nested code: dylibs, .so and .bundle plug-ins (Burst, native plug-ins). Deepest paths first.
while IFS= read -r -d '' item; do
  codesign "${flags[@]}" "$item"
done < <(find "$app/Contents" \( -name "*.dylib" -o -name "*.so" -o -name "*.bundle" \) -print0 | sort -rz)

codesign "${flags[@]}" --entitlements "$entitlements" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
