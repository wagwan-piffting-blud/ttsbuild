#!/bin/bash
# Runs an extension's helper, signed as build_appex.sh shipped it (app-sandbox
# + inherit), under a sandboxed parent that has the extension's read-only
# exception for a voices folder, and under one without it: the exception is
# what lets the engine see the voices. Ad-hoc signed probe apps go in
# ~/.cache/ttsvoice-proof/sandbox; plays nothing.
#
#     bash test/sandbox_probe.sh App.app/Contents/PlugIns/TTSVoice.appex "~/Library/Application Support/engine"

set -euo pipefail

appex=${1:?usage: sandbox_probe.sh <TTSVoice.appex> <~/dir or /dir>}
dir=${2:?usage: sandbox_probe.sh <TTSVoice.appex> <~/dir or /dir>}
here=$(cd "$(dirname "$0")" && pwd -P)
work="$HOME/.cache/ttsvoice-proof/sandbox"
pb=/usr/libexec/PlistBuddy
mkdir -p "$work"
case "$dir" in
    "~/"*) key=com.apple.security.temporary-exception.files.home-relative-path.read-only; path="${dir#\~}" ;;
    *) key=com.apple.security.temporary-exception.files.absolute-path.read-only; path=$dir ;;
esac

xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" -o "$work/probe" "$here/sandbox_parent.swift"
for k in allowed denied; do
    app="$work/Probe-$k.app"
    rm -rf "$app" "$work/$k.entitlements"
    mkdir -p "$app/Contents/MacOS"
    cp "$work/probe" "$app/Contents/MacOS/probe"
    cp -p "$appex/Contents/MacOS/ttsvoice-helper" "$app/Contents/MacOS/ttsvoice-helper"
    $pb -c "Add :CFBundleIdentifier string ttsvoice.sandbox-probe.$k" \
        -c "Add :CFBundleExecutable string probe" \
        -c "Add :CFBundlePackageType string APPL" \
        "$app/Contents/Info.plist" > /dev/null
    $pb -c "Add :com.apple.security.app-sandbox bool true" "$work/$k.entitlements" > /dev/null
    if [ $k = allowed ]; then
        $pb -c "Add :$key array" -c "Add :$key: string '${path%/}/'" "$work/$k.entitlements" > /dev/null
    fi
    codesign --force --sign - --entitlements "$work/$k.entitlements" "$app"
    echo "== sandboxed parent, voices folder $k"
    "$app/Contents/MacOS/probe" "$dir"
done
