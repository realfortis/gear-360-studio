#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
destination="${1:-$PWD/Release}"
mkdir -p "$destination"
destination="$(cd "$destination" && pwd)"
profile="${GEAR360_NOTARY_PROFILE:-}"
identity="${GEAR360_SIGN_IDENTITY:--}"
if [[ -n "$profile" && "$identity" = '-' ]]; then
    printf '%s\n' 'Set GEAR360_SIGN_IDENTITY to a Developer ID Application certificate before notarizing.' >&2
    exit 1
fi

scratch="$(mktemp -d "$destination/.gear360-release.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
GEAR360_ARCH=universal ./build.sh "$scratch"
app="$scratch/Gear 360 Studio.app"
archive="$scratch/Gear 360 Studio.zip"
ditto -c -k --keepParent "$app" "$archive"

if [[ -n "$profile" ]]; then
    xcrun notarytool submit "$archive" --keychain-profile "$profile" --wait --output-format json > "$scratch/notary.json"
    status="$(plutil -extract status raw -o - "$scratch/notary.json")"
    if [[ "$status" != Accepted ]]; then
        cat "$scratch/notary.json" >&2
        exit 1
    fi
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    rm -f -- "$archive"
    ditto -c -k --keepParent "$app" "$archive"
fi
unzip -tq "$archive"
mv -f -- "$archive" "$destination/Gear 360 Studio.zip"
printf '%s\n' "$destination/Gear 360 Studio.zip"
