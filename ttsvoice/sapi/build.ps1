# Build ttsvoice's SAPI 5 engine DLL and stage it for a GUI's installers.
#
#     pwsh -File ttsbuild/ttsvoice/sapi/build.ps1 -Out gui/target/sapi -Helper dectalk-gui.exe -Arch x64,x86
#     pwsh -File ttsbuild/ttsvoice/sapi/build.ps1 -Out gui/target/sapi -Helper dectalk-gui.exe -Arch x86
#
# -Out holds, afterwards, only what an installer puts in <install dir>\sapi\:
#
#     ttsvoice-sapi-x64.dll   for 64-bit programs (with -Arch x64)
#     ttsvoice-sapi-x86.dll   for 32-bit programs (with -Arch x86)
#     ttsvoice-sapi.ini       helper=..\<Helper>, and voices=..\<dir> per -Voices
#
# -Helper is the executable that answers --ttsvoice, as installed in
# <install dir>; -Voices are voice folders under <install dir>, passed to it
# as --voices. An x64 install ships both DLLs, and both use the x64 helper;
# an x86 install ships the x86 one. One DLL binary serves every engine: what
# is the engine's own is in the .ini and, once registered, in its tokens.
#
# On Windows it links with MSVC. On Linux it links as ttsbuild's
# build_targets.common.ps1 links its Windows targets: rust-lld against the
# CRT and SDK that xwin put in ~/.xwin. The CRT is static either way.
# -TargetDir is cargo's target folder (default $env:CARGO_TARGET_DIR, else
# target/ here, which git ignores).

param(
    [Parameter(Mandatory)] [string]$Out,
    [Parameter(Mandatory)] [string]$Helper,
    [string[]]$Arch = @("x64", "x86"),
    [string[]]$Voices = @(),
    [string]$TargetDir = ""
)

$ErrorActionPreference = "Stop"
# pwsh -File passes "x64,x86" as one string
$Arch = @($Arch | ForEach-Object { $_ -split "," } | Where-Object { $_ })
$sapi = $PSScriptRoot
if (-not $TargetDir) { $TargetDir = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { Join-Path $sapi "target" } }
$TargetDir = [System.IO.Path]::GetFullPath($TargetDir)
if (-not (Test-Path $Out)) { New-Item -ItemType Directory -Path $Out | Out-Null }
$Out = (Resolve-Path $Out).Path

$archs = @{
    x64 = @{ t = "x86_64-pc-windows-msvc"; lib = "x86_64"; machine = 0x8664 }
    x86 = @{ t = "i686-pc-windows-msvc"; lib = "x86"; machine = 0x014C }
}
$xwin = Join-Path $HOME ".xwin"

foreach ($f in Get-ChildItem $Out -File -Filter "ttsvoice-sapi*") { Remove-Item $f.FullName -Force }

foreach ($a in $Arch) {
    $x = $archs[$a]
    if (-not $x) { throw "-Arch takes x64 and x86, not $a" }
    if ((& rustup target list --installed) -notcontains $x.t) {
        & rustup target add $x.t
        if ($LASTEXITCODE -ne 0) { throw "rustup target add $($x.t) failed" }
    }
    $v = $x.t.ToUpper().Replace("-", "_")
    $flags = @("-Ctarget-feature=+crt-static")
    if (-not $IsWindows) {
        if (-not (Test-Path (Join-Path $xwin "crt/lib/$($x.lib)"))) {
            throw "linking for Windows needs the MSVC CRT and Windows SDK in ${xwin}: xwin --accept-license --arch x86,x86_64 splat --output $xwin"
        }
        $flags += @(foreach ($d in "crt/lib", "sdk/lib/um", "sdk/lib/ucrt") { "-Lnative=$xwin/$d/$($x.lib)" })
        $flags += "-Clink-arg=/IGNORE:4099"
    }
    # The caller's own cargo runs (a GUI's Tauri build) must not inherit these.
    $saved = @{}
    foreach ($n in "CARGO_TARGET_${v}_RUSTFLAGS", "CARGO_TARGET_${v}_LINKER", "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS") {
        $saved[$n] = [Environment]::GetEnvironmentVariable($n)
    }
    Push-Location $sapi
    try {
        Remove-Item env:RUSTFLAGS, env:CARGO_ENCODED_RUSTFLAGS -ErrorAction SilentlyContinue
        Set-Item "env:CARGO_TARGET_${v}_RUSTFLAGS" ($flags -join " ")
        if (-not $IsWindows) { Set-Item "env:CARGO_TARGET_${v}_LINKER" "rust-lld" }
        & cargo build --release --target $x.t --target-dir $TargetDir
        if ($LASTEXITCODE -ne 0) { throw "ttsvoice-sapi for $($x.t) failed" }
    } finally {
        Pop-Location
        # Not [Environment]::SetEnvironmentVariable($n, $null): PowerShell
        # passes $null as "", which Windows keeps, and cargo then links with
        # an empty linker ("couldn't extract file stem from specified linker").
        foreach ($n in $saved.Keys) {
            if ($null -eq $saved[$n]) {
                Remove-Item "env:$n" -ErrorAction SilentlyContinue
            } else {
                Set-Item "env:$n" $saved[$n]
            }
        }
    }
    $dll = Join-Path $TargetDir "$($x.t)/release/ttsvoice_sapi.dll"
    $b = [System.IO.File]::ReadAllBytes($dll)
    $machine = [BitConverter]::ToUInt16($b, [BitConverter]::ToInt32($b, 0x3C) + 4)
    if ($machine -ne $x.machine) { throw ("{0} is machine 0x{1:x}, not {2}" -f $dll, $machine, $a) }
    Copy-Item $dll (Join-Path $Out "ttsvoice-sapi-$a.dll") -Force
}

$ini = @("helper=..\$Helper") + @(foreach ($d in $Voices) { "voices=..\$d" })
[System.IO.File]::WriteAllText((Join-Path $Out "ttsvoice-sapi.ini"), ($ini -join "`r`n") + "`r`n")
Get-ChildItem $Out -File | Format-Table Name, Length -AutoSize
