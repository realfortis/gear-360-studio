#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
sdk="${GEAR360_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
compiler="${GEAR360_SWIFTC:-$(xcrun --find swiftc)}"
cache="${GEAR360_MODULE_CACHE:-$scratch/module-cache}"
"$compiler" -sdk "$sdk" -target "$(uname -m)-apple-macosx15.0" \
    -module-cache-path "$cache" -swift-version 5 -O -whole-module-optimization -parse-as-library \
    Sources/Media.swift Sources/Stitch.swift Sources/SphericalMP4.swift Sources/Processing.swift \
    Tests/Integration.swift -o "$scratch/integration"
"$scratch/integration" "$scratch/fixtures" "$@"
architecture="$(uname -m)"
cc="${GEAR360_CC:-$(dirname "$compiler")/clang}"
"$cc" -target "$architecture-apple-macosx15.0" -isysroot "$sdk" -c Tests/FakeUSB.c -o "$scratch/fake-usb.o"
"$compiler" -sdk "$sdk" -target "$architecture-apple-macosx15.0" -I USB \
    -module-cache-path "$cache" -swift-version 5 -O -whole-module-optimization -parse-as-library \
    Sources/Media.swift Sources/Stitch.swift Sources/SphericalMP4.swift Sources/CameraImport.swift \
    Tests/CameraIntegration.swift "$scratch/fake-usb.o" -o "$scratch/usb-test"
mkdir "$scratch/usb-fixtures"
"$scratch/usb-test" --fixture "$scratch/usb-fixtures"
if GEAR360_FAKE_USB_STATUS=4 "$scratch/usb-test" > "$scratch/usb-busy.log"; then
    printf '%s\n' 'Expected the simulated macOS USB claim to fail.' >&2
    exit 1
fi
grep -q 'Image Capture service is holding' "$scratch/usb-busy.log"
printf '%s\n' 'PASS macOS camera service conflict diagnosis'
