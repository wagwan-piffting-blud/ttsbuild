#!/bin/bash
# The end-to-end check on a Mac, with an engine's .app already built:
# embeds the extension (ad-hoc unless --sign), registers it, lists its voices
# and renders one with AVSpeechSynthesizer.write into a WAV. Plays nothing.
#
#     bash test/mac_proof.sh --app App.app --helper-in-app app \
#         --bundle-id com.example.app --product App \
#         --voices-dir "~/Library/Application Support/engine" --out /tmp/app.wav [--sign ID]
#
# Works on a copy of the app in ~/Applications/<product>.app, which stays
# registered afterwards; `pluginkit -r` and `lsregister -u` on it undo that.

set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd -P)
app= helper= bundle_id= product= out= sign=- text="Hello, this is a test of the system voice."
dirs=()
while [ $# -gt 0 ]; do
    case "$1" in
        --app) app=$2; shift 2 ;;
        --helper-in-app) helper=$2; shift 2 ;;
        --bundle-id) bundle_id=$2; shift 2 ;;
        --product) product=$2; shift 2 ;;
        --voices-dir) dirs+=(--voices-dir "$2"); shift 2 ;;
        --out) out=$2; shift 2 ;;
        --sign) sign=$2; shift 2 ;;
        --text) text=$2; shift 2 ;;
        *) sed -n '5,8p' "$0" >&2; exit 2 ;;
    esac
done

work="$HOME/.cache/ttsvoice-proof"
mkdir -p "$work" "$HOME/Applications"
copy="$HOME/Applications/$product.app"
lsreg=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [ -d "$copy" ]; then
    pluginkit -r "$copy/Contents/PlugIns/TTSVoice.appex" 2> /dev/null || true
    "$lsreg" -u "$copy" 2> /dev/null || true
    rm -rf "$copy"
fi
ditto "$app" "$copy"

bash "$here/build_appex.sh" --app "$copy" --helper "$copy/Contents/MacOS/$helper" \
    --bundle-id "$bundle_id" --product "$product" "${dirs[@]+"${dirs[@]}"}" --sign "$sign" --resign-app

echo "== the helper, sandboxed as the extension runs it"
appex="$copy/Contents/PlugIns/TTSVoice.appex"
codesign -d --entitlements - "$appex" 2>&1 | sed -n '/Dict/,$p'

echo "== register"
"$lsreg" -f -R "$copy"
pluginkit -a "$appex"
pluginkit -e use -i "$bundle_id.ttsvoice"
sleep 2
pluginkit -m -v -p com.apple.AudioUnit-Speech -i "$bundle_id.ttsvoice"

echo "== list and render"
xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" -o "$work/speak_test" "$here/test/speak_test.swift"
"$work/speak_test" --update
"$work/speak_test" "$bundle_id.ttsvoice." "$out" "$text"
afinfo "$out" | sed -n '1,12p'
