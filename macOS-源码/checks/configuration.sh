#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/PortBridge-check.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -module-cache-path "${SWIFT_MODULECACHE_PATH:-$work/cache}" \
  Settings.swift ForwardingRules.swift checks/ConfigurationTests.swift -o "$work/check"
"$work/check" "$work"
