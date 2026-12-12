#!/bin/sh
# Proves ttsvoice's SAPI DLLs under Wine, in a win64 prefix of their own
# (~/.cache/ttsbuild/wine-sapi unless WINEPREFIX names another; WoW64 runs
# the 32-bit side).
#
#     sh check_wine.sh <install root> <out dir>
#     sh check_wine.sh --installed 'C:\Program Files\DECTalk' <out dir>
#     sh check_wine.sh --setup DECTalk_1.0.0_x86-setup.exe <out dir>
#     sh check_wine.sh --setup DECTalk_1.0.0_x64_en-US.msi <out dir>
#
# <install root> is laid out as an install: the helper executable, and sapi\
# as build.ps1 staged it. It is copied to C:\Program Files\<its name>\ and
# the DLLs it has are registered (regsvr32, 64-bit and SysWOW64). With
# --installed, an installer has done both already, at that folder in the
# prefix. --setup runs a Tauri NSIS setup or MSI silently, checks what it
# installed, uninstalls it and checks that no voice token still names it.
#
# Then the test client (examples/sapi_speak.rs, built here for x64 and x86)
# speaks every ttsvoice token through SpVoice, from each bitness with a DLL,
# into <out dir>, each WAV held to `<helper> --ttsvoice speak` for the same
# voice and text, byte for byte.

set -eu
mode=copy
case "$1" in
    --installed) mode=installed; shift ;;
    --setup) mode=setup; shift ;;
esac
out=$2
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)

: "${WINEPREFIX:=$HOME/.cache/ttsbuild/wine-sapi}"
export WINEPREFIX WINEARCH=win64 WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml="
if [ ! -f "$WINEPREFIX/system.reg" ]; then
    mkdir -p "$WINEPREFIX"
    wine wineboot --init </dev/null >/dev/null 2>&1
    wineserver --wait
fi
# Services started by the first wine call inherit its stdio; keep them off
# any pipe a caller reads to the end.
wineserver -p </dev/null >/dev/null 2>&1 || true
wine cmd /c exit </dev/null >/dev/null 2>&1
# a Linux path as Wine's Z: drive sees it (printf: dash's echo reads backslashes)
z() {
    printf 'Z:%s\n' "$(printf '%s' "$1" | tr / '\\')"
}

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
cp "$td/x86_64-pc-windows-msvc/release/examples/sapi_speak.exe" "$out/sapi_speak-x64.exe"
cp "$td/i686-pc-windows-msvc/release/examples/sapi_speak.exe" "$out/sapi_speak-x86.exe"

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

case $mode in
    copy)
        src=$(cd "$1" && pwd)
        name=$(basename "$src")
        win="C:\\Program Files\\$name"
        root="$WINEPREFIX/drive_c/Program Files/$name"
        rm -rf "$root"
        mkdir -p "$root"
        cp -r "$src/." "$root/"
        ;;
    installed)
        win=$1
        ;;
    setup)
        setup="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
        # Tauri's names: <product>_<version>_<arch>-setup.exe, <product>_<version>_<arch>_<lang>.msi;
        # per machine, it installs to Program Files\<product> (x86: Program Files (x86))
        file=$(basename "$setup")
        product=$(echo "$file" | sed -E 's/_[^_]+_(x64|x86|arm64)(-setup\.exe|_[A-Za-z-]+\.msi)$//')
        case $file in
            *_x86-setup.exe | *_x86_*.msi) win="C:\\Program Files (x86)\\$product" ;;
            *) win="C:\\Program Files\\$product" ;;
        esac
        # as on Windows 10 and 11, WebView2 is there; otherwise the setup fetches it
        wine reg add 'HKCU\SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' \
            /v pv /t REG_SZ /d 140.0.0.0 /f </dev/null >/dev/null 2>&1
        step "install $file"
        case $file in
            *.msi) wine msiexec /i "$(z "$setup")" /qn </dev/null >/dev/null 2>&1 && ok || bad "msiexec exit $?" ;;
            *) wine "$setup" /S </dev/null >/dev/null 2>&1 && ok || bad "exit $?" ;;
        esac
        ;;
esac
if [ $mode != copy ]; then
    root=$(wine winepath -u "$win" </dev/null 2>/dev/null | tr -d '\r')
    root=${root%/}
fi
[ -d "$root/sapi" ] || { echo "FAILED: no $win\\sapi"; exit 1; }
helper=$(sed -n 's/^helper=\.\.\\\(.*\)\r$/\1/p' "$root/sapi/ttsvoice-sapi.ini")

# an x86 install has no x64 DLL
archs=""
for arch in x64 x86; do
    [ -f "$root/sapi/ttsvoice-sapi-$arch.dll" ] || continue
    archs="$archs $arch"
    [ $mode = copy ] || continue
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
    wine "$out/sapi_speak-$arch.exe" list </dev/null 2>/dev/null | tr -d '\r' > "$out/list-$arch.txt" || true
    sed 's/^/    /' "$out/list-$arch.txt"
    # "<token key> <voice id>" for each ttsvoice token
    awk '/\\Tokens\\ttsvoice-/ { sub(/.*\\Tokens\\/, ""); id = $0 }
         /^    TtsvoiceVoice=/ { sub(/^    TtsvoiceVoice=/, ""); if (id != "") print id, $0; id = "" }' \
        "$out/list-$arch.txt" > "$out/pairs-$arch.txt"
    [ -s "$out/pairs-$arch.txt" ] || bad "$arch: no ttsvoice tokens listed"
    while read -r id voice; do
        step "$arch SpVoice $id"
        wav="$out/$arch-$id.wav"
        if ! wine "$out/sapi_speak-$arch.exe" speak "$id" "$(z "$wav")" </dev/null >/dev/null 2>&1; then
            bad "sapi_speak failed"
            continue
        fi
        if [ ! -f "$out/ref-$voice.raw" ]; then
            printf '%s' "$text" | wine "$root/$helper" --ttsvoice speak --voice "$voice" 2>/dev/null > "$out/ref-$voice.raw"
        fi
        if tail -c +45 "$wav" | cmp -s - "$out/ref-$voice.raw"; then
            ok "$(($(stat -c %s "$wav") - 44)) bytes, identical to $helper --ttsvoice speak"
        else
            bad "differs from $helper --ttsvoice speak ($(stat -c %s "$wav") vs $(stat -c %s "$out/ref-$voice.raw"))"
        fi
    done < "$out/pairs-$arch.txt"
done

if [ $mode = setup ]; then
    step "uninstall"
    case $file in
        *.msi) wine msiexec /x "$(z "$setup")" /qn </dev/null >/dev/null 2>&1 && ok || bad "msiexec exit $?" ;;
        *) wine "$win\\uninstall.exe" /S </dev/null >/dev/null 2>&1 && ok || bad "exit $?" ;;
    esac
    # NSIS's uninstaller copies itself to %TEMP% and returns at once
    i=0
    while [ -e "$root/$helper" ] && [ $i -lt 60 ]; do
        sleep 1
        i=$((i + 1))
    done
    step "$win removed"
    if [ -e "$root/$helper" ]; then bad "$helper is still there"; else ok; fi
    for arch in $archs; do
        step "$arch: no token names $win"
        n=$(wine "$out/sapi_speak-$arch.exe" list </dev/null 2>/dev/null | tr -d '\r' | grep -c -F "TtsvoiceHelper=$win\\" || true)
        if [ "$n" = 0 ]; then ok; else bad "$n still do"; fi
    done
fi

[ $fail = 0 ] && echo "all passed" || echo "some checks FAILED"
exit $fail
