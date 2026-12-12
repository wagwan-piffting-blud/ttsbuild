#!/bin/sh
# Proves ttsvoice's SAPI DLLs under Wine, in a win64 prefix of their own
# (~/.cache/ttsbuild/wine-sapi; WoW64 runs the 32-bit side).
#
#     sh check_wine.sh <install root> <out dir>
#
# <install root> is laid out as an install: the helper executable, and sapi\
# as build.ps1 staged it. It is copied to C:\Program Files\<its name>\, both
# DLLs it has are registered (regsvr32, 64-bit and SysWOW64), and the test client
# (examples/sapi_speak.rs, built here for x64 and x86) speaks every ttsvoice
# token through SpVoice from both bitnesses into <out dir>, each WAV held to
# `<helper> --ttsvoice speak` for the same voice and text, byte for byte.

set -eu
root=$(cd "$1" && pwd)
out=$2
here=$(cd "$(dirname "$0")" && pwd)
name=$(basename "$root")
mkdir -p "$out"
out=$(cd "$out" && pwd)

export WINEPREFIX="$HOME/.cache/ttsbuild/wine-sapi" WINEARCH=win64 WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml="
if [ ! -f "$WINEPREFIX/system.reg" ]; then
    mkdir -p "$WINEPREFIX"
    wine wineboot --init </dev/null >/dev/null 2>&1
    wineserver --wait
fi
# Services started by the first wine call inherit its stdio; keep them off
# any pipe a caller reads to the end.
wineserver -p </dev/null >/dev/null 2>&1 || true
wine cmd /c exit </dev/null >/dev/null 2>&1

x=$HOME/.xwin
build() {
    t=$1
    lib=$2
    v=$(echo "$t" | tr 'a-z-' 'A-Z_')
    env -u RUSTFLAGS \
        "CARGO_TARGET_${v}_RUSTFLAGS=-Ctarget-feature=+crt-static -Lnative=$x/crt/lib/$lib -Lnative=$x/sdk/lib/um/$lib -Lnative=$x/sdk/lib/ucrt/$lib -Clink-arg=/IGNORE:4099" \
        "CARGO_TARGET_${v}_LINKER=rust-lld" \
        cargo build --release --quiet --example sapi_speak --target "$t" --manifest-path "$here/Cargo.toml"
}
build x86_64-pc-windows-msvc x86_64
build i686-pc-windows-msvc x86
td=${CARGO_TARGET_DIR:-$here/target}
dest="$WINEPREFIX/drive_c/Program Files/$name"
rm -rf "$dest"
mkdir -p "$dest"
cp -r "$root/." "$dest/"
cp "$td/x86_64-pc-windows-msvc/release/examples/sapi_speak.exe" "$dest/sapi_speak-x64.exe"
cp "$td/i686-pc-windows-msvc/release/examples/sapi_speak.exe" "$dest/sapi_speak-x86.exe"
win="C:\\Program Files\\$name"
helper=$(sed -n 's/^helper=\.\.\\\(.*\)\r$/\1/p' "$root/sapi/ttsvoice-sapi.ini")

fail=0
step() {
    printf '%s ... ' "$1"
}
ok() {
    echo "ok${1:+: $1}"
}
bad() {
    echo "FAILED: $1"
    fail=1
}

# an x86 install has no x64 DLL
archs=""
for arch in x64 x86; do
    [ -f "$root/sapi/ttsvoice-sapi-$arch.dll" ] || continue
    archs="$archs $arch"
    regsvr32=regsvr32
    [ $arch = x86 ] && regsvr32='C:\windows\syswow64\regsvr32.exe'
    step "$regsvr32 ttsvoice-sapi-$arch.dll"
    if wine "$regsvr32" /s "$win\\sapi\\ttsvoice-sapi-$arch.dll" </dev/null >/dev/null 2>&1; then ok; else bad "exit $?"; fi
done
[ -n "$archs" ] || bad "no DLL in $root/sapi"

text="Hello, this is a test of the system voice."
rm -f "$out"/ref-*.raw
for arch in $archs; do
    echo "--- $arch client: voices SAPI lists"
    wine "$dest/sapi_speak-$arch.exe" list </dev/null 2>/dev/null | tr -d '\r' > "$out/list-$arch.txt" || true
    sed 's/^/    /' "$out/list-$arch.txt"
    # "<token key> <voice id>" for each ttsvoice token
    awk '/\\Tokens\\ttsvoice-/ { sub(/.*\\Tokens\\/, ""); id = $0 }
         /^    TtsvoiceVoice=/ { sub(/^    TtsvoiceVoice=/, ""); if (id != "") print id, $0; id = "" }' \
        "$out/list-$arch.txt" > "$out/pairs-$arch.txt"
    [ -s "$out/pairs-$arch.txt" ] || bad "$arch: no ttsvoice tokens listed"
    while read -r id voice; do
        step "$arch SpVoice $id"
        wav="$out/$arch-$id.wav"
        if ! wine "$dest/sapi_speak-$arch.exe" speak "$id" "Z:$(echo "$wav" | tr / '\\')" </dev/null >/dev/null 2>&1; then
            bad "sapi_speak failed"
            continue
        fi
        if [ ! -f "$out/ref-$voice.raw" ]; then
            printf '%s' "$text" | wine "$dest/$helper" --ttsvoice speak --voice "$voice" 2>/dev/null > "$out/ref-$voice.raw"
        fi
        if tail -c +45 "$wav" | cmp -s - "$out/ref-$voice.raw"; then
            ok "$(($(stat -c %s "$wav") - 44)) bytes, identical to $helper --ttsvoice speak"
        else
            bad "differs from $helper --ttsvoice speak ($(stat -c %s "$wav") vs $(stat -c %s "$out/ref-$voice.raw"))"
        fi
    done < "$out/pairs-$arch.txt"
done

[ $fail = 0 ] && echo "all passed" || echo "some checks FAILED"
exit $fail
