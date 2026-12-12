#!/bin/bash
# Launches an app's TTSVoice.appex the way the system would, sandbox and all,
# without the speech service: a copy registered as an ordinary generator audio
# unit (augn, com.apple.AudioUnit), which auval loads out of process. Its log
# then shows whether the sandboxed helper found the voices. The copy is
# unregistered and deleted afterwards. Plays nothing.
#
#     bash test/generator_probe.sh ~/Applications/App.app

set -euo pipefail

app=${1:?usage: generator_probe.sh <app with Contents/PlugIns/TTSVoice.appex>}
pb=/usr/libexec/PlistBuddy
lsreg=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
work="$HOME/.cache/ttsvoice-proof"
probe="$work/TTSVoiceProbe.app"
appex="$probe/Contents/PlugIns/TTSVoice.appex"

cleanup() {
    pluginkit -r "$appex" 2> /dev/null || true
    "$lsreg" -u "$probe" 2> /dev/null || true
    rm -rf "$probe"
}
mkdir -p "$work"
cleanup
trap cleanup EXIT
ditto "$app" "$probe"

id=$($pb -c "Print :CFBundleIdentifier" "$probe/Contents/Info.plist").probe
ac=":NSExtension:NSExtensionAttributes:AudioComponents:0"
subtype=$($pb -c "Print $ac:subtype" "$appex/Contents/Info.plist")
$pb -c "Set :CFBundleIdentifier $id" "$probe/Contents/Info.plist"
$pb -c "Set :CFBundleIdentifier $id.ttsvoice" \
    -c "Set :NSExtension:NSExtensionPointIdentifier com.apple.AudioUnit" \
    -c "Set $ac:type augn" \
    -c "Set $ac:name 'TTSVoice: probe'" \
    "$appex/Contents/Info.plist"
codesign --force --sign - --options runtime --preserve-metadata=entitlements "$appex"
codesign --force --sign - --options runtime --preserve-metadata=entitlements,flags "$probe"

"$lsreg" -f -R "$probe"
pluginkit -a "$appex"
pluginkit -e use -i "$id.ttsvoice"
# the registrar takes in a containing app's audio units once the app has run
open -g -j "$probe"
sleep 4
osascript -e "tell application id \"$id\" to quit" > /dev/null 2>&1 || true
for i in $(seq 1 30); do
    auval -a 2> /dev/null | grep -q "augn  *$subtype  *Ttsv" && break
    [ "$i" -lt 30 ] || echo "the audio component registrar has not listed augn $subtype Ttsv after 30 s"
    sleep 1
done
start=$(date "+%Y-%m-%d %H:%M:%S")
auval -v augn "$subtype" Ttsv | sed -n '/VALIDATING/,/AU VALIDATION/p' | head -30 || true
sleep 1
/usr/bin/log show --start "$start" --info --debug \
    --predicate "process == \"TTSVoice\" OR process == \"ttsvoice-helper\" OR (eventMessage CONTAINS \"TTSVoice\" AND eventMessage CONTAINS[c] \"deny\")" |
    grep -v "^Timestamp" | cut -c1-300 | head -40
