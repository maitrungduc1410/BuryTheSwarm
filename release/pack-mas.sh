#!/usr/bin/env bash
# Re-signs a staged Unity app in place and produces a Mac App Store installer.
set -euo pipefail

fail() { printf 'Mac App Store: %s\n' "$*" >&2; exit 1; }

dry_run=false
if [ "${1:-}" = --dry-run ]; then
  dry_run=true
  shift
fi
[ "$#" -eq 3 ] || fail "Usage: $0 [--dry-run] <app> <output.pkg> <X.Y.Z>"
app=$1
pkg=$2
version=$3
release_dir="$(cd "$(dirname "$0")" && pwd)"
plist="$app/Contents/Info.plist"
profile="$app/Contents/embedded.provisionprofile"
plist_buddy=/usr/libexec/PlistBuddy
bundle_id=com.dmai.BuryTheSwarm

[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Version must be plain major.minor.patch'
[ -f "$plist" ] || fail "Missing $plist"
[ "$("$plist_buddy" -c 'Print :CFBundleIdentifier' "$plist")" = "$bundle_id" ] || fail "Expected bundle ID $bundle_id"
[ "$("$plist_buddy" -c 'Print :CFBundleShortVersionString' "$plist")" = "$version" ] || fail "Expected game version $version in Info.plist"
"$plist_buddy" -c 'Print :LSMinimumSystemVersion' "$plist" >/dev/null
executable=$("$plist_buddy" -c 'Print :CFBundleExecutable' "$plist")
architectures=$(lipo -archs "$app/Contents/MacOS/$executable")
[[ " $architectures " == *' x86_64 '* && " $architectures " == *' arm64 '* ]] || fail 'Expected a Universal player'

pack_flags=(--component "$app" /Applications)
if [ "$dry_run" = true ]; then
  identity=${MAS_APP_IDENTITY:--}
  team_id=${TEAM_ID:-LOCALTEST0}
  timestamp=--timestamp=none
  build_number=1
  [ ! -e "$profile" ] || fail 'Use a fresh Unity build without an embedded provisioning profile'
else
  identity=${MAS_APP_IDENTITY:?missing app signing identity}
  team_id=${TEAM_ID:?missing Apple Team ID}
  timestamp=--timestamp
  pack_flags+=(--sign "${MAS_INSTALLER_IDENTITY:?missing installer signing identity}")
  [ -z "${MAS_KEYCHAIN:-}" ] || pack_flags+=(--keychain "$MAS_KEYCHAIN")
fi
[[ "$team_id" =~ ^[A-Z0-9]{10}$ ]] || fail 'Apple Team ID must contain ten letters or digits'

# Remove quarantine and restore execute permission after extracting a build made on Linux.
chmod +x "$app"/Contents/MacOS/*
xattr -cr "$app"
if [ "$dry_run" = false ]; then
  build_number=$(ruby "$release_dir/mas-app-store-connect.rb" "$bundle_id" "$identity" "$profile")
fi
printf 'Mac App Store build %s (%s)\n' "$build_number" "$version"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'build_number=%s\n' "$build_number" >> "$GITHUB_OUTPUT"
fi

"$plist_buddy" -c "Set :CFBundleVersion $build_number" "$plist"
plutil -replace ITSAppUsesNonExemptEncryption -bool NO "$plist"
plutil -replace LSApplicationCategoryType -string public.app-category.games "$plist"

entitlements=$(mktemp)
trap 'rm -f "$entitlements"' EXIT
cp "$release_dir/BuryTheSwarm-mas.entitlements" "$entitlements"
"$plist_buddy" -c "Set :com.apple.application-identifier $team_id.$bundle_id" "$entitlements"
"$plist_buddy" -c "Set :com.apple.developer.team-identifier $team_id" "$entitlements"

sign_flags=(--force "$timestamp" --options runtime --sign "$identity")
[ -z "${MAS_KEYCHAIN:-}" ] || sign_flags+=(--keychain "$MAS_KEYCHAIN")
while IFS= read -r -d '' item; do
  codesign "${sign_flags[@]}" "$item"
done < <(find "$app/Contents" -depth \( -name '*.dylib' -o -name '*.so' -o -name '*.bundle' -o -name '*.framework' -o -name '*.xpc' -o -name '*.app' \) -print0)

codesign "${sign_flags[@]}" --entitlements "$entitlements" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
productbuild "${pack_flags[@]}" "$pkg"
