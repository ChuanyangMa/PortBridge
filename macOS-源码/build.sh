#!/bin/bash
set -eu
cd "$(dirname "$0")"
destination="${1:-$PWD/dist}"
mkdir -p "$destination"
destination="$(cd "$destination" && pwd)"
staging="$(mktemp -d "${TMPDIR:-/tmp}/PortBridge-build.XXXXXXXX")"
trap 'rm -rf "$staging"' EXIT
app="$staging/PortBridge.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers"
for arch in arm64 x86_64; do
    xcrun clang -target "${arch}-apple-macos14.0" -Wall -Wextra -O2 PortBridgeSSH.c \
        -o "$staging/PortBridgeSSH-$arch"
    xcrun swiftc -target "${arch}-apple-macos14.0" -swift-version 5 -parse-as-library -O \
        -module-cache-path "${SWIFT_MODULECACHE_PATH:-$staging/module-cache}" \
        main.swift Interface.swift ForwardingRules.swift ForwardingSidebar.swift RoutePanel.swift Forwarder.swift Settings.swift \
        -o "$staging/PortBridge-$arch"
done
xcrun lipo -create "$staging/PortBridgeSSH-arm64" "$staging/PortBridgeSSH-x86_64" -output "$app/Contents/Helpers/PortBridgeSSH"
/usr/bin/codesign --force --sign - "$app/Contents/Helpers/PortBridgeSSH"
xcrun lipo -create "$staging/PortBridge-arm64" "$staging/PortBridge-x86_64" -output "$app/Contents/MacOS/PortBridge"
cp Info.plist "$app/Contents/"
cp PortBridge.icns ../Assets/transfer.svg "$app/Contents/Resources/"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/ditto "$app" "$destination/PortBridge.app"
