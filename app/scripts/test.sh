#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
build="$(mktemp -d "${TMPDIR:-/tmp}/poppy-tests.XXXXXXXX")"
trap 'rm -rf "$build"' EXIT

if (( $# == 0 )); then
    set -- tests/*Tests.swift
fi

for suite in "$@"; do
    echo "Running $suite"
    xcrun swiftc -target "$(uname -m)-apple-macosx15.0" \
        Poppy/Support/NotificationCountdown.swift \
        -parse-as-library -swift-version 6 -default-isolation MainActor \
        Poppy/Support/LoginItemController.swift \
        Poppy/Models/*.swift Poppy/Services/*.swift Poppy/Stores/*.swift \
        Poppy/Support/InstallTerminationController.swift \
        Poppy/Support/AppLifecycleController.swift \
        "$suite" -o "$build/tests"
    "$build/tests"
done
