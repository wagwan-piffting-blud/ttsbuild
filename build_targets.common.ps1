# The build steps every TTS engine shares. Each repo's build_targets.ps1
# sets $Root and its per-app values ($Bin, $CrateDir, $Select, $MacPath,
# $Flags, Invoke-AppPre, Get-AppArtifact, optionally Get-AppPrebuilt, and the
# $Check* cases), then
# dot-sources this, so it runs in that script's scope. $PSScriptRoot here is
# this folder, never the repo's; everything repo-relative goes through $Root.
#
# Runs under PowerShell 7 (pwsh) on Linux. Every target built here is linked by
# Rust's own bundled rust-lld, so there is no cross toolchain to install. Linux
# is musl, so each binary is static with no runtime dependency on the target.
# Windows is MSVC with the C runtime linked statically, so no VC++
# redistributable is needed; rust-lld links it as lld-link against the CRT and
# Windows SDK libraries that xwin downloads from Microsoft into ~/.xwin, once:
#
#     cargo install xwin --locked
#     xwin --accept-license --arch x86,x86_64 splat --output ~/.xwin
#
# macOS cannot be linked from here, so it goes to the Mac over ssh:
# build_macos.sh builds both slices, lipos them into one universal binary,
# signs and notarizes it. -MacPath must be THIS checkout as the Mac sees it (a
# share), because the result is picked up from dist/ on this side. It runs
# first, so the keychain password prompt comes while you are still here.
# Started as a terminal's own program (a .desktop launcher with Terminal=true,
# `kitty pwsh -File build_targets.ps1`), it builds the same targets, macOS
# included, and waits for Enter before the window closes, on success or failure.
#
# -Check renders every check case in the repo's per-app block through every
# binary built in this run and demands that each output's SHA256 equal the one
# from windows-amd64.
# The reference is rendered twice, once as "ref", so run-to-run determinism is
# checked as well. Windows binaries run under Wine, in a prefix of their own
# (~/.cache/ttsbuild/wine, made on first use) so no other prefix is touched;
# Linux ones here, the ARM ones through qemu-user on the CPU model they target
# (`sudo apt install qemu-user-static`); both macOS slices on the Mac over ssh,
# the Intel one under Rosetta. Everything the check reads or writes must be on
# the share the Mac sees. A failed check leaves its renders in dist/.check.

if (-not $Root -or -not $Bin) {
    throw "build_targets.common.ps1 is dot-sourced by a repo's build_targets.ps1, not run on its own"
}

# Started as the terminal's own program, the window would close on the result
# before it could be read.
$OwnWindow = (Get-Process -Id $PID).Parent.ProcessName -in "kitty", "konsole", "xterm", "alacritty", "foot", "wezterm-gui"
trap {
    if ($OwnWindow) {
        Write-Host ""
        Write-Host "FAILED: $_" -ForegroundColor Red
        [void](Read-Host "press Enter to close")
    }
    break
}

$XwinDir = Join-Path $HOME ".xwin"
$WinePrefix = Join-Path $HOME ".cache/ttsbuild/wine"

# n     short name, also the -Only key and the dist filename suffix
# t     rust target triple
# arch  what the built binary must report, so a mis-targeted build cannot ship
# run   where -Check runs it: wine, here (natively or through qemu), or mac
# lib   the xwin library folder a Windows target links against
$targets = @(
    @{ n = "macos-universal"; t = ""; os = "macos";
       note = "Apple silicon + Intel, built on $MacHost"; arch = "Mach-O/arm64+x86_64"; run = "mac";
       out = "$Bin-macos-universal" },
    @{ n = "windows-amd64"; t = "x86_64-pc-windows-msvc"; os = "windows"; lib = "x86_64";
       note = "Windows 10/11 64-bit"; arch = "PE/x86-64"; run = "wine";
       out = "$Bin-windows-amd64.exe" },
    @{ n = "windows-x86"; t = "i686-pc-windows-msvc"; os = "windows"; lib = "x86";
       note = "32-bit Windows"; arch = "PE/x86"; run = "wine";
       out = "$Bin-windows-x86.exe" },
    @{ n = "linux-amd64"; t = "x86_64-unknown-linux-musl"; os = "linux";
       note = "64-bit Linux PC, server, Docker, WSL"; arch = "ELF/x86-64/64"; run = "here";
       out = "$Bin-linux-amd64" },
    # i686, not i586: i686 does its floating point in SSE2 like every other
    # x86 target here, where i586's x87 would round differently.
    @{ n = "linux-x86"; t = "i686-unknown-linux-musl"; os = "linux";
       note = "32-bit x86 Linux, Pentium 4 or newer"; arch = "ELF/x86/32"; run = "here";
       out = "$Bin-linux-x86" },
    @{ n = "linux-arm64"; t = "aarch64-unknown-linux-musl"; os = "linux";
       note = "64-bit Raspberry Pi OS: Pi 3/4/5, Zero 2 W"; arch = "ELF/AArch64/64"; run = "here"; qemu = "aarch64";
       out = "$Bin-linux-arm64" },
    @{ n = "linux-armv7"; t = "armv7-unknown-linux-musleabihf"; os = "linux";
       note = "32-bit Raspberry Pi OS on Pi 2/3/4"; arch = "ELF/ARM/32"; run = "here"; qemu = "arm -cpu cortex-a7";
       out = "$Bin-linux-armv7" },
    @{ n = "linux-armv6"; t = "arm-unknown-linux-musleabihf"; os = "linux";
       note = "Pi 1, Pi Zero / Zero W"; arch = "ELF/ARM/32"; run = "here"; qemu = "arm -cpu arm1176";
       out = "$Bin-linux-armv6" }
)

if ($Only -and -not ($targets | Where-Object { $_.n -eq $Only })) {
    throw "-Only $Only is not a target: $(($targets | ForEach-Object { $_.n }) -join ', ')"
}
if ($Check -and -not $CheckRuns) { throw "-Check: $Bin has no check cases" }

# All flags go through CARGO_TARGET_<TRIPLE>_RUSTFLAGS, so a stray RUSTFLAGS
# would replace them wholesale.
Remove-Item env:RUSTFLAGS, env:CARGO_ENCODED_RUSTFLAGS -ErrorAction SilentlyContinue
foreach ($x in $targets) {
    if (-not $x.t) { continue }
    $v = $x.t.ToUpper().Replace("-", "_")
    $f = @("-Ctarget-feature=+crt-static") + $Flags.all + $Flags[$x.os]
    if ($x.lib) {
        $f += @(foreach ($d in "crt/lib", "sdk/lib/um", "sdk/lib/ucrt") { "-Lnative=$XwinDir/$d/$($x.lib)" })
        # The CRT's objects name PDBs on Microsoft's build machine (LNK4099).
        $f += "-Clink-arg=/IGNORE:4099"
    }
    Set-Item "env:CARGO_TARGET_${v}_RUSTFLAGS" ($f -join " ")
    Set-Item "env:CARGO_TARGET_${v}_LINKER" "rust-lld"
}

function Get-TargetDir {
    if ($env:CARGO_TARGET_DIR) { return $env:CARGO_TARGET_DIR }
    return Join-Path $Root "$CrateDir/target"
}

# What the file header actually says. It is also the first thing worth
# checking on "exec format error".
function Get-BinArch([string]$path) {
    $b = [System.IO.File]::ReadAllBytes($path)
    if ($b.Length -ge 20 -and $b[0] -eq 0x7F -and $b[1] -eq 0x45 -and $b[2] -eq 0x4C -and $b[3] -eq 0x46) {
        $bits = if ($b[4] -eq 2) { 64 } else { 32 }
        $machine = $b[18] -bor ($b[19] -shl 8)
        switch ($machine) {
            0x28 { return "ELF/ARM/$bits" }
            0x03 { return "ELF/x86/$bits" }
            0x3E { return "ELF/x86-64/$bits" }
            0xB7 { return "ELF/AArch64/$bits" }
            default { return ("ELF/0x{0:x}/{1}" -f $machine, $bits) }
        }
    }
    if ($b.Length -ge 0x40 -and $b[0] -eq 0x4D -and $b[1] -eq 0x5A) {
        $pe = [BitConverter]::ToInt32($b, 0x3C)
        $machine = [BitConverter]::ToUInt16($b, $pe + 4)
        switch ($machine) {
            0x8664 { return "PE/x86-64" }
            0x014C { return "PE/x86" }
            0xAA64 { return "PE/ARM64" }
            default { return ("PE/0x{0:x}" -f $machine) }
        }
    }
    # Fat Mach-O: big-endian count, then 20 bytes per slice led by its cputype.
    if ($b.Length -ge 8 -and $b[0] -eq 0xCA -and $b[1] -eq 0xFE -and $b[2] -eq 0xBA -and $b[3] -eq 0xBE) {
        $n = ([int]$b[4] -shl 24) -bor ([int]$b[5] -shl 16) -bor ([int]$b[6] -shl 8) -bor $b[7]
        $slices = @()
        for ($i = 0; $i -lt $n; $i++) {
            $o = 8 + 20 * $i
            $cpu = ([int]$b[$o] -shl 24) -bor ([int]$b[$o + 1] -shl 16) -bor ([int]$b[$o + 2] -shl 8) -bor $b[$o + 3]
            switch ($cpu) {
                0x0100000C { $slices += "arm64" }
                0x01000007 { $slices += "x86_64" }
                default { $slices += ("0x{0:x}" -f $cpu) }
            }
        }
        return "Mach-O/" + (($slices | Sort-Object) -join "+")
    }
    if ($b.Length -ge 4 -and $b[0] -eq 0xCF -and $b[1] -eq 0xFA -and $b[2] -eq 0xED -and $b[3] -eq 0xFE) {
        return "Mach-O/single"
    }
    return "unknown"
}

# A repo's Get-AppPrebuilt, when it has one, may return a binary made outside
# this script (loqng's profile-guided windows-amd64); that target is then not
# built here at all.
function Get-Prebuilt($x) {
    if (Get-Command Get-AppPrebuilt -CommandType Function -ErrorAction SilentlyContinue) {
        return Get-AppPrebuilt $x
    }
}

function Get-Shipped($b) {
    if ($NoDist) { return $b.Source }
    return Join-Path (Resolve-Path $Dist).Path $b.Name
}

# A prefix Wine makes for itself maps Z: to /.
function ConvertTo-WinePath([string]$p) { return "Z:" + $p.Replace("/", "\") }

# $MacPath is $Root as the Mac sees it, so a path elsewhere maps by
# climbing both until one holds it.
function ConvertTo-MacPath([string]$p) {
    $full = [System.IO.Path]::GetFullPath($p).TrimEnd("/")
    $base = $Root.TrimEnd("/")
    $mac = $MacPath.TrimEnd("/")
    while (-not ($full -eq $base -or $full.StartsWith("$base/", [StringComparison]::Ordinal))) {
        $up = Split-Path $base -Parent
        if (-not $up -or $mac -notmatch "/[^/]+$") { throw "$p is not on the share the Mac sees" }
        $base = $up.TrimEnd("/")
        $mac = $mac -replace "/[^/]+$", ""
    }
    return $mac + $full.Substring($base.Length)
}

# "arm -cpu cortex-a7" -> the qemu-user binary for arm, then its options.
# qemu-user-static names it qemu-arm-static, qemu-user plain qemu-arm.
function Get-QemuArgv([string]$spec) {
    $w = -split $spec
    foreach ($n in "qemu-$($w[0])-static", "qemu-$($w[0])") {
        if (Get-Command $n -CommandType Application -ErrorAction SilentlyContinue) {
            return @($n) + @($w | Select-Object -Skip 1)
        }
    }
    throw "-Check runs the ARM binaries through qemu-user: sudo apt install qemu-user-static"
}

# The overrides skip the Mono and Gecko installs a new prefix would offer.
function Initialize-Wine {
    if (-not (Get-Command wine -CommandType Application -ErrorAction SilentlyContinue)) {
        throw "-Check runs the Windows binaries under Wine, which is not installed"
    }
    $env:WINEPREFIX = $WinePrefix
    $env:WINEDEBUG = "-all"
    $env:WINEDLLOVERRIDES = "mscoree,mshtml="
    if (Test-Path (Join-Path $WinePrefix "system.reg")) { return }
    Write-Host "making the Wine prefix $WinePrefix" -ForegroundColor DarkGray
    New-Item -ItemType Directory -Force -Path (Split-Path $WinePrefix -Parent) | Out-Null
    # wineserver writes the registry out when it exits, so wait for that.
    & wine wineboot --init | Out-Null
    & wineserver --wait
    if (-not (Test-Path (Join-Path $WinePrefix "system.reg"))) { throw "wineboot did not make $WinePrefix" }
}

# The previous binary is set aside rather than deleted, so a Mac that is off
# does not cost the last good build; a file left in dist/ afterwards is then
# known to be this run's.
function Build-Mac($x) {
    $p = Join-Path $Root "dist/$($x.out)"
    $prev = "$p.prev"
    if (Test-Path $p) { Move-Item $p $prev -Force }
    try {
        # Start-Process gives ssh this terminal outright. Run as `& ssh` inside
        # this function, whose result is assigned, the remote output would be
        # captured, keychain prompt included. Start-Process joins its arguments
        # and .NET splits them again on spaces outside double quotes, hence the
        # quotes around the remote command.
        $ssh = Start-Process ssh -ArgumentList @("-t", $MacHost, "`"cd '$MacPath' && sh build_macos.sh`"") `
            -NoNewWindow -Wait -PassThru
        if ($ssh.ExitCode -ne 0) { throw "macos-universal failed" }
        if (-not (Test-Path $p)) { throw "$p not here - is $MacPath this checkout?" }
    } catch {
        if (Test-Path $prev) { Move-Item $prev $p -Force }
        throw
    }
    if (Test-Path $prev) { Remove-Item $prev -Force }
    return $p
}

# ---- check -------------------------------------------------------------------

function Get-CheckCases {
    foreach ($r in $CheckRuns) {
        $ps = if ($null -ne $r.p) { $r.p } else { 0..($CheckPhrases.Count - 1) }
        foreach ($i in $ps) {
            [pscustomobject]@{ Name = "$($r.k)-p$i"; Phrase = $i; Args = $r.a }
        }
    }
}

function Expand-CheckArgs($case, $paths, [string]$work, [string]$sep, [string]$tag) {
    $map = @{ in = "$work${sep}p$($case.Phrase).txt"; out = "$work$sep$tag-$($case.Name).wav" }
    foreach ($k in $paths.Keys) { $map[$k] = $paths[$k] }
    foreach ($a in $case.Args) {
        $s = $a
        foreach ($k in $map.Keys) { $s = $s.Replace("{$k}", $map[$k]) }
        $s
    }
}

function ConvertTo-ShArg([string]$s) { return "'" + $s.Replace("'", "'\''") + "'" }

# One script per target, rendering up to $2 cases at once; a failed render is
# written to $1 by name. Every render reads /dev/null, so no Wine console takes
# the terminal over while several run at once.
function Write-RenderScript([string]$path, [string[]]$lines) {
    $sh = @(
        'fails="$1"; max="$2"; n=0',
        'run() { t=$1; shift; "$@" </dev/null >/dev/null 2>&1 || echo "$t exited $?" >> "$fails"; }',
        'go() { run "$@" & n=$((n + 1)); if [ $n -ge "$max" ]; then wait; n=0; fi; }'
    ) + $lines + @("wait")
    [System.IO.File]::WriteAllText($path, ($sh -join "`n") + "`n")
}

function Invoke-Check {
    $t0 = Get-Date
    $cases = @(Get-CheckCases)
    foreach ($k in @($CheckPaths.Keys)) {
        $CheckPaths[$k] = [System.IO.Path]::GetFullPath($CheckPaths[$k])
        if (-not (Test-Path $CheckPaths[$k])) { throw "-Check: {$k} is $($CheckPaths[$k]), which is not there" }
    }
    $work = Join-Path $Root "dist/.check"
    if (Test-Path $work) { Remove-Item -Recurse -Force $work }
    New-Item -ItemType Directory -Path $work | Out-Null
    for ($i = 0; $i -lt $CheckPhrases.Count; $i++) {
        [System.IO.File]::WriteAllBytes((Join-Path $work "p$i.txt"), [System.Text.Encoding]::ASCII.GetBytes($CheckPhrases[$i]))
    }

    $ref = $built | Where-Object { $_.Target -eq "windows-amd64" } | Select-Object -First 1
    $refExe = if ($ref) { Get-Shipped $ref } else { Join-Path (Get-TargetDir) "x86_64-pc-windows-msvc/release/$Bin.exe" }
    if (-not (Test-Path $refExe)) { throw "-Check needs a windows-amd64 build at $refExe" }

    # tag -> how it runs; macos-universal is two of them, one per slice
    $runs = @([pscustomobject]@{ Tag = "ref"; Run = "wine"; Exe = $refExe; Qemu = $null })
    foreach ($b in $built) {
        if ($b.Run -eq "mac") {
            foreach ($s in "arm64", "x86_64") {
                $runs += [pscustomobject]@{ Tag = "macos-$s"; Run = "mac"; Exe = $b.Source; Qemu = "arch -$s" }
            }
        } else {
            $runs += [pscustomobject]@{ Tag = $b.Target; Run = $b.Run; Exe = (Get-Shipped $b); Qemu = $b.Qemu }
        }
    }

    $localRuns = @($runs | Where-Object { $_.Run -ne "mac" })
    $macRuns = @($runs | Where-Object { $_.Run -eq "mac" })
    $procs = @()

    if ($macRuns) {
        $mWork = ConvertTo-MacPath $work
        $mPaths = @{}
        foreach ($k in $CheckPaths.Keys) { $mPaths[$k] = ConvertTo-MacPath $CheckPaths[$k] }
        $lines = foreach ($r in $macRuns) {
            $exe = ConvertTo-MacPath $r.Exe
            foreach ($c in $cases) {
                $argv = @("$($r.Tag)/$($c.Name)") + @(-split $r.Qemu) + @($exe) + @(Expand-CheckArgs $c $mPaths $mWork "/" $r.Tag)
                "go " + (($argv | ForEach-Object { ConvertTo-ShArg $_ }) -join " ")
            }
        }
        Write-RenderScript (Join-Path $work "run-macos.sh") $lines
        $procs += Start-Process ssh -NoNewWindow -PassThru -ArgumentList @(
            "-n", $MacHost, "`"sh '$mWork/run-macos.sh' '$mWork/fails-macos.txt' `$(sysctl -n hw.ncpu)`"")
    }

    # The ref is a Windows binary, so Wine is always needed.
    Initialize-Wine
    $wWork = ConvertTo-WinePath $work
    $wPaths = @{}
    foreach ($k in $CheckPaths.Keys) { $wPaths[$k] = ConvertTo-WinePath $CheckPaths[$k] }
    $per = [math]::Max(2, [math]::Floor([Environment]::ProcessorCount / $localRuns.Count))
    foreach ($r in $localRuns) {
        if ($r.Run -eq "wine") {
            $pre = @("wine")
            $lines = foreach ($c in $cases) {
                $argv = @($c.Name) + $pre + @($r.Exe) + @(Expand-CheckArgs $c $wPaths $wWork "\" $r.Tag)
                "go " + (($argv | ForEach-Object { ConvertTo-ShArg $_ }) -join " ")
            }
        } else {
            $pre = @(if ($r.Qemu) { Get-QemuArgv $r.Qemu })
            $lines = foreach ($c in $cases) {
                $argv = @($c.Name) + $pre + @($r.Exe) + @(Expand-CheckArgs $c $CheckPaths $work "/" $r.Tag)
                "go " + (($argv | ForEach-Object { ConvertTo-ShArg $_ }) -join " ")
            }
        }
        Write-RenderScript (Join-Path $work "run-$($r.Tag).sh") $lines
        $procs += Start-Process sh -NoNewWindow -PassThru -ArgumentList @(
            "`"$work/run-$($r.Tag).sh`"", "`"$work/fails-$($r.Tag).txt`"", $per)
    }
    $procs | Wait-Process

    $refHash = @{}
    foreach ($c in $cases) {
        $f = Join-Path $work "ref-$($c.Name).wav"
        if (-not (Test-Path $f)) { throw "the reference failed on $($c.Name); see $work" }
        $refHash[$c.Name] = (Get-FileHash $f -Algorithm SHA256).Hash.ToLower()
    }
    Write-Host ""
    Write-Host "reference SHA256 (windows-amd64):" -ForegroundColor DarkGray
    foreach ($c in $cases) { Write-Host ("  {0}  {1}" -f $refHash[$c.Name], $c.Name) -ForegroundColor DarkGray }
    Write-Host ""

    $fail = 0
    foreach ($r in ($runs | Where-Object { $_.Tag -ne "ref" })) {
        $bad = @()
        foreach ($c in $cases) {
            $f = Join-Path $work "$($r.Tag)-$($c.Name).wav"
            if (-not (Test-Path $f)) { $bad += "$($c.Name) (no output)"; continue }
            $h = (Get-FileHash $f -Algorithm SHA256).Hash.ToLower()
            if ($h -ne $refHash[$c.Name]) { $bad += "$($c.Name) ($($h.Substring(0, 16)))" }
        }
        if ($bad.Count -eq 0) {
            Write-Host ("  {0,-16} identical  {1}/{1}" -f $r.Tag, $cases.Count) -ForegroundColor Green
        } else {
            Write-Host ("  {0,-16} DIFFERS    {1}/{2}: {3}" -f $r.Tag, ($cases.Count - $bad.Count), $cases.Count, ($bad -join ", ")) -ForegroundColor Red
            $fail++
        }
    }
    foreach ($f in Get-ChildItem $work -Filter "fails-*.txt") {
        Get-Content $f.FullName | ForEach-Object { Write-Host "  $($f.BaseName.Substring(6)): $_" -ForegroundColor Red }
    }
    Write-Host ("  {0} cases x {1} binaries in {2:n0} s" -f $cases.Count, ($runs.Count - 1), ((Get-Date) - $t0).TotalSeconds) -ForegroundColor DarkGray
    if ($fail) { throw "$fail binaries differ from windows-amd64; renders kept in $work" }
    Remove-Item -Recurse -Force $work
}

# ---- build -------------------------------------------------------------------

Invoke-AppPre

Push-Location $CrateDir
try {
    $installed = (& rustup target list --installed) -split "`r?`n"
} finally {
    Pop-Location
}

$built = @()
foreach ($x in $targets) {
    if ($Only -and $x.n -ne $Only) { continue }
    if ($x.os -eq "macos" -and $NoMac -and -not $Only) { continue }

    Write-Host ""
    Write-Host "=== $($x.n): $(if ($x.t) { $x.t } else { 'aarch64 + x86_64-apple-darwin' }) " -NoNewline
    Write-Host "($($x.note))" -ForegroundColor DarkGray

    if ($NoBuild) {
        $p = Join-Path $Dist $x.out
    } elseif ($x.os -eq "macos") {
        $p = Build-Mac $x
    } elseif ($pre = Get-Prebuilt $x) {
        Write-Host "  using $pre, built already" -ForegroundColor DarkGray
        $p = $pre
    } else {
        if ($x.lib -and -not (Test-Path (Join-Path $XwinDir "crt/lib/$($x.lib)"))) {
            throw "$($x.n) links against the MSVC CRT and Windows SDK in $XwinDir, which has no $($x.lib) libraries; run: xwin --accept-license --arch x86,x86_64 splat --output $XwinDir"
        }
        if ($installed -notcontains $x.t) {
            Write-Host "installing rust target $($x.t)" -ForegroundColor DarkGray
            Push-Location $CrateDir
            try {
                & rustup target add $x.t
                if ($LASTEXITCODE -ne 0) { throw "rustup target add $($x.t) failed" }
            } finally {
                Pop-Location
            }
        }

        # cargo reads .cargo/config.toml and rust-toolchain.toml from the
        # working directory, not the manifest's.
        # The binary's own release asset name, for --update (calver/SPEC.md)
        $env:TTSBUILD_ASSET = $x.out
        Push-Location $CrateDir
        try {
            & cargo build --release @Select --target $x.t
            if ($LASTEXITCODE -ne 0) { throw "$($x.n) failed" }
        } finally {
            Pop-Location
            Remove-Item Env:TTSBUILD_ASSET -ErrorAction SilentlyContinue
        }

        $src = if ($x.os -eq "windows") { "$Bin.exe" } else { $Bin }
        $p = Get-AppArtifact $x (Join-Path (Get-TargetDir) "$($x.t)/release/$src")
    }

    if (-not (Test-Path $p)) { throw "missing $p" }
    $got = Get-BinArch $p
    if ($got -ne $x.arch) { throw "$($x.n): built $got, expected $($x.arch)" }
    # A binary that came through Windows or a share has no execute bit, and a
    # copy keeps the mode of its source.
    if ($x.os -ne "windows") {
        $i = Get-Item $p
        $i.UnixFileMode = $i.UnixFileMode -bor [System.IO.UnixFileMode]"UserExecute, GroupExecute, OtherExecute"
    }
    $built += [pscustomobject]@{
        Target = $x.n
        Source = (Resolve-Path $p).Path
        Name   = $x.out
        Arch   = $got
        Run    = $x.run
        Qemu   = $x.qemu
        MB     = [math]::Round((Get-Item $p).Length / 1MB, 2)
    }
}

Write-Host ""
$built | Format-Table Target, Name, Arch, MB -AutoSize

if (-not $NoDist) {
    if (-not (Test-Path $Dist)) { New-Item -ItemType Directory -Path $Dist | Out-Null }
    $distFull = (Resolve-Path $Dist).Path
    foreach ($b in $built) {
        $dst = Join-Path $distFull $b.Name
        if ($b.Source -ne $dst) { Copy-Item $b.Source $dst -Force }
    }
    Get-ChildItem $distFull -File | Select-Object Name, Length | Format-Table -AutoSize
    Write-Host "collected into $distFull" -ForegroundColor Green
}

if ($Check) { Invoke-Check }

if ($OwnWindow) {
    Write-Host ""
    [void](Read-Host "done; press Enter to close")
}
