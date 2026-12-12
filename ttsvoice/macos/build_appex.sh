#!/bin/bash
# Builds the ttsvoice speech extension, an AVSpeechSynthesisProviderAudioUnit
# for macOS 13+, and embeds it in an engine's .app as
# Contents/PlugIns/TTSVoice.appex. It holds nothing of any engine: it runs the
# helper given here, copied into it, as `--ttsvoice voices` and
# `--ttsvoice serve` (PROTOCOL.md), and offers every voice that lists.
#
#     bash build_appex.sh --app App.app --helper App.app/Contents/MacOS/app \
#         --bundle-id com.example.app --product App \
#         --voices-dir "~/Library/Application Support/engine" \
#         --voices-dir "/Library/Application Support/engine" \
#         [--move-resource PATH]... [--sign IDENTITY] [--resign-app]
#
# --helper      an executable that answers --ttsvoice: the engine's universal
#               CLI, or the GUI's own binary (it answers too)
# --bundle-id   the app's; the extension is <bundle-id>.ttsvoice and its voices
#               <bundle-id>.ttsvoice.<voice id>
# --product     the GUI's productName, for the extension's names
# --voices-dir  repeatable: a folder the extension may read voices from,
#               "~/..." in the user's home. The extension is sandboxed, so these
#               become read-only temporary-exception entitlements, and each is
#               passed to the helper as --voices.
# --move-resource PATH
#               repeatable: the app's Contents/Resources/PATH moves into the
#               extension's Contents/Resources/PATH, so files that both read
#               (voice data) are in the app once. The extension reads its own
#               bundle with no exception; the app's binary finds them at
#               Contents/PlugIns/TTSVoice.appex/Contents/Resources/PATH.
# --sign        a codesign identity; default "-", ad-hoc
# --resign-app  sign the app again afterwards, keeping its entitlements and
#               flags. Without it the caller must, as embedding breaks the app's seal.
#
# Signing goes inside out: the helper (app-sandbox + inherit), then the
# extension (app-sandbox + the folders), then, with --resign-app, the app.
# Needs Xcode's swiftc. Builds arm64 + x86_64.

set -euo pipefail

usage() {
    sed -n '8,13p' "$0" >&2
    exit 2
}

app= helper= bundle_id= product= sign=- resign=
dirs=()
moves=()
while [ $# -gt 0 ]; do
    case "$1" in
        --app) app=${2:?}; shift 2 ;;
        --helper) helper=${2:?}; shift 2 ;;
        --bundle-id) bundle_id=${2:?}; shift 2 ;;
        --product) product=${2:?}; shift 2 ;;
        --voices-dir) dirs+=("${2:?}"); shift 2 ;;
        --move-resource) moves+=("${2:?}"); shift 2 ;;
        --sign) sign=${2:?}; shift 2 ;;
        --resign-app) resign=1; shift ;;
        *) usage ;;
    esac
done
[ -n "$app" ] && [ -n "$helper" ] && [ -n "$bundle_id" ] && [ -n "$product" ] || usage
[ -d "$app/Contents" ] || { echo "build_appex.sh: $app is not an app bundle" >&2; exit 1; }
[ -x "$helper" ] || { echo "build_appex.sh: $helper is not executable" >&2; exit 1; }

here=$(cd "$(dirname "$0")" && pwd -P)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ext_id="$bundle_id.ttsvoice"
appex="$work/TTSVoice.appex"
mkdir -p "$appex/Contents/MacOS"

sdk=$(xcrun --sdk macosx --show-sdk-path)
for arch in arm64 x86_64; do
    xcrun --sdk macosx swiftc -sdk "$sdk" -target "$arch-apple-macos13.0" -O -swift-version 5 \
        -parse-as-library -application-extension -module-name TTSVoice \
        -Xlinker -e -Xlinker _NSExtensionMain \
        -o "$work/TTSVoice-$arch" "$here"/Sources/*.swift
done
lipo -create -output "$appex/Contents/MacOS/TTSVoice" "$work/TTSVoice-arm64" "$work/TTSVoice-x86_64"

helper_name=ttsvoice-helper
cp "$helper" "$appex/Contents/MacOS/$helper_name"
chmod 755 "$appex/Contents/MacOS/$helper_name"

for r in "${moves[@]+"${moves[@]}"}"; do
    from="$app/Contents/Resources/$r"
    # a second run finds it in the extension the first one embedded
    [ -e "$from" ] || from="$app/Contents/PlugIns/TTSVoice.appex/Contents/Resources/$r"
    [ -e "$from" ] || { echo "build_appex.sh: --move-resource $r is not in $app/Contents/Resources" >&2; exit 1; }
    mkdir -p "$(dirname "$appex/Contents/Resources/$r")"
    mv "$from" "$appex/Contents/Resources/$r"
    (cd "$app/Contents/Resources" && rmdir -p "$(dirname "$r")" 2> /dev/null) || true
done

# pb FILE COMMAND...: one PlistBuddy run per command, as it aborts on ~20 -c at once
pb() {
    local f=$1 c
    shift
    for c in "$@"; do
        /usr/libexec/PlistBuddy -c "$c" "$f" > /dev/null
    done
}

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist" 2> /dev/null || echo 1.0)
# A component's subtype, four characters from the product; the manufacturer
# has a capital, as codes of all lower case are Apple's.
subtype=$(printf '%s' "$product" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9' | cut -c1-4)
while [ ${#subtype} -lt 4 ]; do subtype="${subtype}_"; done
ac=":NSExtension:NSExtensionAttributes:AudioComponents:0"
plist="$appex/Contents/Info.plist"
pb "$plist" \
    "Add :CFBundleDevelopmentRegion string en" \
    "Add :CFBundleDisplayName string '$product Voices'" \
    "Add :CFBundleExecutable string TTSVoice" \
    "Add :CFBundleIdentifier string $ext_id" \
    "Add :CFBundleInfoDictionaryVersion string 6.0" \
    "Add :CFBundleName string '$product Voices'" \
    "Add :CFBundlePackageType string XPC!" \
    "Add :CFBundleShortVersionString string $version" \
    "Add :CFBundleVersion string $version" \
    "Add :CFBundleSupportedPlatforms array" \
    "Add :CFBundleSupportedPlatforms:0 string MacOSX" \
    "Add :LSMinimumSystemVersion string 13.0" \
    "Add :NSExtension dict" \
    "Add :NSExtension:NSExtensionPointIdentifier string com.apple.AudioUnit-Speech" \
    "Add :NSExtension:NSExtensionPrincipalClass string TTSVoiceAudioUnitFactory" \
    "Add :NSExtension:NSExtensionAttributes dict" \
    "Add :NSExtension:NSExtensionAttributes:AudioComponents array" \
    "Add $ac dict" \
    "Add $ac:type string ausp" \
    "Add $ac:subtype string $subtype" \
    "Add $ac:manufacturer string Ttsv" \
    "Add $ac:name string 'TTSVoice: $product'" \
    "Add $ac:description string '$product voices'" \
    "Add $ac:version integer 1" \
    "Add $ac:sandboxSafe bool true" \
    "Add $ac:tags array" \
    "Add :TTSVoiceHelper string $helper_name" \
    "Add :TTSVoiceDirs array"

ent="$work/appex.entitlements"
pb "$ent" "Add :com.apple.security.app-sandbox bool true"
home_rel="com.apple.security.temporary-exception.files.home-relative-path.read-only"
abs="com.apple.security.temporary-exception.files.absolute-path.read-only"
for d in "${dirs[@]+"${dirs[@]}"}"; do
    pb "$plist" "Add :TTSVoiceDirs: string '$d'"
    case "$d" in
        "~/"*) key=$home_rel; path="${d#\~}" ;;
        /*) key=$abs; path=$d ;;
        *) echo "build_appex.sh: --voices-dir $d is neither ~/... nor absolute" >&2; exit 1 ;;
    esac
    /usr/libexec/PlistBuddy -c "Print :$key" "$ent" > /dev/null 2>&1 || pb "$ent" "Add :$key array"
    pb "$ent" "Add :$key: string '${path%/}/'"
done

helper_ent="$work/helper.entitlements"
pb "$helper_ent" \
    "Add :com.apple.security.app-sandbox bool true" \
    "Add :com.apple.security.inherit bool true"

ts=--timestamp
[ "$sign" = - ] && ts=--timestamp=none
codesign --force --options runtime $ts --sign "$sign" --identifier "$ext_id.helper" \
    --entitlements "$helper_ent" "$appex/Contents/MacOS/$helper_name"
codesign --force --options runtime $ts --sign "$sign" --entitlements "$ent" "$appex"
codesign --verify --strict --verbose=2 "$appex"

mkdir -p "$app/Contents/PlugIns"
rm -rf "$app/Contents/PlugIns/TTSVoice.appex"
ditto "$appex" "$app/Contents/PlugIns/TTSVoice.appex"
echo "embedded $ext_id in $app"

if [ -n "$resign" ]; then
    codesign --force --options runtime $ts --sign "$sign" \
        --preserve-metadata=entitlements,requirements,flags "$app"
    codesign --verify --strict --verbose=2 "$app"
fi
