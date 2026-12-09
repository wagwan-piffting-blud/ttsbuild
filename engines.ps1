# Every engine that carries this repo as its ttsbuild submodule, for the
# scripts here that act on all of them (build_mac_all.ps1, bump_engines.ps1).
# Dot-sourced. dir is the folder holding the engine's build_targets.ps1 and
# ttsbuild/, under $Docs here and $MacDocs on the Mac; bin is its macOS
# binary in dist/. A script may set $Docs first, to work on copies elsewhere.

if (-not $Docs) { $Docs = "/home/wags/Documents" }
$MacDocs = "/Users/wags/mnt/wags-desktop-documents"
$Engines = @(
    @{ n = "dect";   dir = "dect";             bin = "dectalk-macos-universal" },
    @{ n = "loqng";  dir = "loq/loqng";        bin = "loqdave-macos-universal" },
    @{ n = "vtpaul"; dir = "vtpaul/vtpaul-rs"; bin = "vtpaul-macos-universal" },
    @{ n = "ceps";   dir = "ceps/ceps-rs";     bin = "cep6-macos-universal" },
    @{ n = "ssrs";   dir = "ssrs_re/ss-rs-ng"; bin = "ss-rs-ng-macos-universal" }
)
