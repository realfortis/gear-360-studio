#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
destination="${1:-$PWD/Build}"
mkdir -p "$destination"
destination="$(cd "$destination" && pwd)"
app="$destination/Gear 360 Studio.app"
scratch="$(mktemp -d "$destination/.gear360-build.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
bundle="$scratch/Gear 360 Studio.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
sdk="${GEAR360_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
compiler="${GEAR360_SWIFTC:-$(xcrun --find swiftc)}"
architecture="${GEAR360_ARCH:-$(uname -m)}"
cache="${GEAR360_MODULE_CACHE:-$scratch/module-cache}"
identity="${GEAR360_SIGN_IDENTITY:--}"
executable="$bundle/Contents/MacOS/Gear 360 Studio"

compile() {
    local arch="$1"
    local binary="$2"
    local cc="${GEAR360_CC:-$(dirname "$compiler")/clang}"
    local usb="$scratch/usb-$arch.o"
    "$cc" -target "$arch-apple-macosx15.0" -isysroot "$sdk" -O2 -c USB/GearUSB.c -o "$usb"
    "$compiler" -sdk "$sdk" -target "$arch-apple-macosx15.0" \
        -module-cache-path "$cache" -swift-version 5 -O -parse-as-library \
        -I USB -framework IOKit -framework CoreFoundation Sources/*.swift "$usb" -o "$binary"
}
case "$architecture" in
    universal)
        compile x86_64 "$scratch/intel"
        compile arm64 "$scratch/apple-silicon"
        "$(dirname "$compiler")/lipo" -create "$scratch/intel" "$scratch/apple-silicon" -output "$executable"
        ;;
    x86_64|arm64) compile "$architecture" "$executable" ;;
    *) printf 'Unknown architecture: %s\n' "$architecture" >&2; exit 1 ;;
esac
cp Info.plist "$bundle/Contents/Info.plist"
cp THIRD-PARTY-NOTICES.txt "$bundle/Contents/Resources/"
cp Resources/AppIcon.icns "$bundle/Contents/Resources/"
if [[ "$identity" = '-' ]]; then
    codesign --force --sign - "$bundle"
else
    codesign --force --options runtime --timestamp --sign "$identity" "$bundle"
fi
codesign --verify --strict "$bundle"
if [[ -e "$app" ]]; then
    mv -- "$app" "$scratch/previous.app"
fi
if ! mv -- "$bundle" "$app"; then
    if [[ -e "$scratch/previous.app" ]]; then mv -- "$scratch/previous.app" "$app"; fi
    exit 1
fi
printf '%s\n' "$app"
