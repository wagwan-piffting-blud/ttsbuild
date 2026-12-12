# Dot-sourced by every engine's gui/build_targets.ps1: the release version
# CI hands a GUI build (SPEC.md beside this file). Outside a release run
# each of these adds nothing.

# More `cargo tauri build` arguments: the release's semver and MSI version,
# from TTSBUILD_TAURI_CONFIG, as a file (a JSON string would need quoting
# through every shell on the way).
function Get-TauriVersionArgs {
    if (-not $env:TTSBUILD_TAURI_CONFIG) { return @() }
    $f = Join-Path ([System.IO.Path]::GetTempPath()) "ttsbuild-tauri-$PID.json"
    [System.IO.File]::WriteAllText($f, $env:TTSBUILD_TAURI_CONFIG)
    return @("--config", $f)
}

# More `docker build` arguments for a GUI's linux/Dockerfile, which declares
# these three as ARGs.
function Get-DockerVersionArgs {
    $a = @()
    foreach ($n in "TTSBUILD_VERSION", "TTSBUILD_REPO", "TTSBUILD_TAURI_CONFIG") {
        $v = [Environment]::GetEnvironmentVariable($n)
        if ($v) { $a += @("--build-arg", "$n=$v") }
    }
    return $a
}

# Tauri's bundler marks the app binary with the installer it is bundling
# (__TAURI_BUNDLE_TYPE_VAR_NSS, _MSI), and the updater picks the installer by
# that mark. The portable .exe is a copy of the binary after bundling, so it
# goes back to unknown: it then offers the release page instead of running
# an installer.
function Reset-BundleType([string]$exe) {
    $bytes = [System.IO.File]::ReadAllBytes($exe)
    $text = [System.Text.Encoding]::Latin1.GetString($bytes)
    $changed = $false
    foreach ($mark in "__TAURI_BUNDLE_TYPE_VAR_NSS", "__TAURI_BUNDLE_TYPE_VAR_MSI") {
        $i = $text.IndexOf($mark, [System.StringComparison]::Ordinal)
        if ($i -ge 0) {
            $unk = [System.Text.Encoding]::ASCII.GetBytes("__TAURI_BUNDLE_TYPE_VAR_UNK")
            [System.Array]::Copy($unk, 0, $bytes, $i, $unk.Length)
            $changed = $true
        }
    }
    if ($changed) { [System.IO.File]::WriteAllBytes($exe, $bytes) }
}
