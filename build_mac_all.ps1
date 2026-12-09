# Build, sign and notarize the macOS universal binary of every TTS engine on
# the Mac, then hold both slices of each to its windows-amd64 reference.
#
#     pwsh -File /home/wags/Documents/ttsbuild/build_mac_all.ps1
#     pwsh -File /home/wags/Documents/ttsbuild/build_mac_all.ps1 -Only loqng,ceps
#     pwsh -File /home/wags/Documents/ttsbuild/build_mac_all.ps1 -NoCheck
#
# The builds share ONE ssh -t session, so the login keychain is unlocked once,
# by the first build_macos.sh, and the rest find it unlocked. A keychain
# unlocked in one ssh login is still locked in the next, so the per-repo
# `build_targets.ps1 -Only macos-universal` would ask once per engine.
# Started as a terminal's own program (a .desktop launcher with Terminal=true,
# `kitty pwsh -File build_mac_all.ps1`), it runs the same way and waits for
# Enter before the window closes, on success or failure.
#
# The Mac sees $Docs at $MacDocs over NFS (/etc/exports here; kept mounted by
# ~/Library/LaunchAgents/com.wags.nfs-mounts.plist there).
#
# Each engine's previous binary in dist/ is set aside and put back if its
# build fails, so a failed run never leaves a half-made one behind. The check
# runs each repo's `build_targets.ps1 -Only macos-universal -NoBuild -Check`,
# which needs that repo's windows-amd64 build as the reference.

param(
    [string[]]$Only = @(),
    [string]$MacHost = "wags@192.168.1.86",
    [switch]$NoCheck
)

$ErrorActionPreference = "Stop"

$OwnWindow = (Get-Process -Id $PID).Parent.ProcessName -in "kitty", "konsole", "xterm", "alacritty", "foot", "wezterm-gui"
trap {
    if ($OwnWindow) {
        Write-Host ""
        Write-Host "FAILED: $_" -ForegroundColor Red
        [void](Read-Host "press Enter to close")
    }
    break
}

$Docs = "/home/wags/Documents"
$MacDocs = "/Users/wags/mnt/wags-desktop-documents"
$engines = @(
    @{ n = "dect";   dir = "dect";             bin = "dectalk-macos-universal" },
    @{ n = "loqng";  dir = "loq/loqng";        bin = "loqdave-macos-universal" },
    @{ n = "vtpaul"; dir = "vtpaul/vtpaul-rs"; bin = "vtpaul-macos-universal" },
    @{ n = "ceps";   dir = "ceps/ceps-rs";     bin = "cep6-macos-universal" },
    @{ n = "ssrs";   dir = "ssrs_re/ss-rs-ng"; bin = "ss-rs-ng-macos-universal" }
)
foreach ($o in $Only) {
    if (-not ($engines | Where-Object { $_.n -eq $o })) {
        throw "-Only $o is not an engine: $(($engines | ForEach-Object { $_.n }) -join ', ')"
    }
}
if ($Only) { $engines = @($engines | Where-Object { $Only -contains $_.n }) }

# Without the share, or an engine's ttsbuild submodule, every build fails late
# and the same way, so both are looked for first.
$need = ($engines | ForEach-Object { "test -f '$MacDocs/$($_.dir)/ttsbuild/build_macos.common.sh'" }) -join " && "
& ssh -n -o ConnectTimeout=5 $MacHost $need
if ($LASTEXITCODE -ne 0) {
    throw "$MacHost does not see each engine's ttsbuild/ under ${MacDocs}: is the share mounted, and was git submodule update --init run in each engine?"
}

foreach ($e in $engines) {
    $e.local = "$Docs/$($e.dir)"
    $e.mac  = "$MacDocs/$($e.dir)"
    $e.out  = Join-Path $e.local "dist/$($e.bin)"
    $e.prev = "$($e.out).prev"
    $e.ok   = Join-Path $e.local "dist/.mac-ok"
    if (-not (Test-Path (Join-Path $e.local "dist"))) { New-Item -ItemType Directory (Join-Path $e.local "dist") | Out-Null }
    if (Test-Path $e.ok) { Remove-Item $e.ok -Force }
    if (Test-Path $e.out) { Move-Item $e.out $e.prev -Force }
}

# Start-Process joins its arguments and .NET splits them again on spaces
# outside double quotes, so the remote command goes in double quotes and holds
# only single ones.
$remote = @("fail=0")
foreach ($e in $engines) {
    $remote += "echo; echo '##### $($e.n)'; if (cd '$($e.mac)' && sh build_macos.sh); then touch '$($e.mac)/dist/.mac-ok'; else fail=1; fi"
}
$remote += 'exit $fail'

$t0 = Get-Date
# Start-Process hands ssh the terminal outright, so the keychain prompt shows;
# `& ssh` output can be captured instead.
Start-Process ssh -ArgumentList @("-t", $MacHost, "`"$($remote -join '; ')`"") -NoNewWindow -Wait | Out-Null

$results = @()
foreach ($e in $engines) {
    $built = Test-Path $e.ok
    if ($built) {
        Remove-Item $e.ok -Force
        if (Test-Path $e.prev) { Remove-Item $e.prev -Force }
    } else {
        if (Test-Path $e.prev) { Move-Item $e.prev $e.out -Force }
    }
    $results += [pscustomobject]@{ Engine = $e.n; Build = $(if ($built) { "ok" } else { "FAILED" }); Check = "-"; Dir = $e.local }
}

if (-not $NoCheck) {
    $ps = (Get-Process -Id $PID).Path
    foreach ($r in ($results | Where-Object { $_.Build -eq "ok" })) {
        Write-Host ""
        Write-Host "##### $($r.Engine): both slices against windows-amd64" -ForegroundColor Cyan
        Push-Location $r.Dir
        try {
            & $ps -NoProfile -File ./build_targets.ps1 -Only macos-universal -NoBuild -Check -MacHost $MacHost
            $r.Check = if ($LASTEXITCODE -eq 0) { "identical" } else { "FAILED" }
        } finally {
            Pop-Location
        }
    }
}

Write-Host ""
$results | Format-Table Engine, Build, Check -AutoSize
Write-Host ("{0:n1} min" -f ((Get-Date) - $t0).TotalMinutes) -ForegroundColor DarkGray
$failed = @($results | Where-Object { $_.Build -ne "ok" -or $_.Check -eq "FAILED" })

if ($OwnWindow) {
    Write-Host ""
    $msg = if ($failed) { "$($failed.Count) engine(s) FAILED; press Enter to close" } else { "done; press Enter to close" }
    [void](Read-Host $msg)
}
if ($failed) { exit 1 }
