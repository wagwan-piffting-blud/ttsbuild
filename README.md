# ttsbuild

The build, check and release steps shared by five TTS engine ports:

| Engine | Repo | Binary |
|---|---|---|
| DECtalk 4.60 (NWS) | [dectalk-rs](https://github.com/wagwan-piffting-blud/dectalk-rs) | `dectalk` |
| Loquendo Dave | [ENDEC_Dave](https://github.com/wagwan-piffting-blud/ENDEC_Dave), in `loqng/` | `loqdave` |
| VoiceText / NeoSpeech Paul | [vtns-rs](https://github.com/wagwan-piffting-blud/vtns-rs) | `vtpaul` |
| Cepstral | [cep6-rs](https://github.com/wagwan-piffting-blud/cep6-rs) | `cep6` |
| ScanSoft 2004 / RealSpeak 2006 Tom | [scansoft_realspeak_re](https://github.com/wagwan-piffting-blud/scansoft_realspeak_re), in `ss-rs-ng/` | `ss-rs-ng` |

Each engine carries this repo as a submodule at `ttsbuild/`, next to its own
`build_targets.ps1` and `build_macos.sh`. Those hold what is the engine's own
(binary name, cargo selection, signing identity, notary key, check cases) and
then load the shared steps from here.

## Targets

Every engine ships the same eight files:

| Target | Rust triple | Built |
|---|---|---|
| `macos-universal` | `aarch64-apple-darwin` + `x86_64-apple-darwin` | on a Mac, signed and notarized |
| `windows-amd64` | `x86_64-pc-windows-msvc` | on Linux, static CRT |
| `windows-x86` | `i686-pc-windows-msvc` | on Linux, static CRT |
| `linux-amd64` | `x86_64-unknown-linux-musl` | static |
| `linux-x86` | `i686-unknown-linux-musl` | static, SSE2 |
| `linux-arm64` | `aarch64-unknown-linux-musl` | static |
| `linux-armv7` | `armv7-unknown-linux-musleabihf` | static |
| `linux-armv6` | `arm-unknown-linux-musleabihf` | static |

Rust's bundled `rust-lld` links all of the Linux and Windows ones; the Windows
ones link against the MSVC CRT and Windows SDK libraries that
[xwin](https://github.com/Jake-Shadle/xwin) downloads.

## Files

| File | What it is |
|---|---|
| `build_targets.common.ps1` | Builds the Linux and Windows targets, has the Mac build its one, collects all eight in `dist/`, and with `-Check` holds every binary's output to `windows-amd64`'s, byte for byte |
| `build_macos.common.sh` | Runs on the Mac: builds both slices, lipos them, signs, checks, notarizes |
| `build_mac_all.ps1` | Builds every engine's Mac binary in one ssh session, so the keychain is unlocked once |
| `bump_engines.ps1` | Points every engine's `ttsbuild` submodule at this repo's `origin/main` (or `-To` a commit) and commits it there |
| `engines.ps1` | The engines both of those act on, and where each lives here and on the Mac |
| `.github/workflows/engine.yml` | The reusable CI workflow each engine's `build.yml` calls |
| `.github/workflows/caches.yml` | The reusable job each engine's `build.yml` runs after a green run on `main`: deletes the cache entries that run did not use |
| `.github/scripts/drop_caches.sh` | What `caches.yml` runs; also works from a shell with `gh` logged in |
| `.github/workflows/gui-base.yml` | Builds and publishes `docker/gui-base` to ghcr.io for amd64 and arm64 |
| `.github/actions/macos-signing` | The CI step that puts the Developer ID identity and notary key where a `build_macos.sh` (CLI or GUI) looks |
| `docker/gui-base/` | The image every GUI's `linux/Dockerfile` builds in: Ubuntu 22.04, Tauri's build dependencies, Rust, `cargo-tauri`, sccache |
| `ttsvoice/` | System voices for every engine: the `--ttsvoice` protocol, its checker, and the SAPI 5, macOS and speech-dispatcher front ends ([below](#system-voices-ttsvoice)) |
| `calver/` | Release versions and updates: how a release is numbered and how every binary knows its own (`SPEC.md`), the CLIs' `--version`/`--check-update`/`--update`, the GUIs' updater, and CI's tag reservation and update manifests |

## Local builds (Debian)

Once:

```sh
sudo apt install powershell wine qemu-user-static
cargo install xwin --locked
xwin --accept-license --arch x86,x86_64 splat --output ~/.xwin
```

Then, from an engine checkout:

```sh
pwsh -File build_targets.ps1 -NoMac -Check    # Linux + Windows, checked
pwsh -File build_targets.ps1 -Check           # all eight; the Mac over ssh
```

`-Check` runs Windows binaries under Wine in a prefix of their own
(`~/.cache/ttsbuild/wine`), ARM ones under qemu-user, and both Mac slices on
the Mac. The Mac builds from the checkout itself, which it mounts over NFS at
`/Users/wags/mnt/wags-desktop-documents` (`/etc/exports` here,
`~/Library/LaunchAgents/com.wags.nfs-mounts.plist` there).

## CI

`engine.yml` builds all eight targets on every push and pull request with the
same scripts as above: `build_targets.ps1 -NoMac` on Ubuntu, `build_macos.sh`
on a macOS runner. An engine with a GUI builds its macOS CLI in the GUI's macOS
job, beside the GUI at a lower priority: the account runs five macOS jobs at
once, and five engines with a job each for CLI and GUI queued for up to 8
minutes. Every push to `main` is also signed, notarized and released
as `vYYYY.MM.DD` (UTC), with `.1`, `.2` and so on for later pushes the same
day, and a `SHA256SUMS`. The run's first job reserves that tag and every build
compiles its version in, so each binary knows which release it is
(`calver/SPEC.md`). Release files carry no version in their names
(`LoqDave_x64-setup.exe`), so a `releases/latest/download/<name>` link never
changes; the GUIs' updater reads the release's `latest.json`.

An engine with a GUI (DECTalk, LoqDave, VTNS, Ceps, ss-rs-ng; all Tauri 2)
passes `gui_dir`, and its installers join the same release. Tauri links each
platform's own webview, so nothing there cross-builds; each target gets a
runner of its own, driven by the GUI's own `gui/build_targets.ps1` and
`gui/build_macos.sh`:

| GUI target | Runner | Files |
|---|---|---|
| `windows-amd64` | `windows-2025` | NSIS `*_x64-setup.exe`, WiX `*_x64_en-US.msi`, standalone `*_x64-portable.exe` |
| `windows-x86` (`gui_x86`) | `windows-2025` | NSIS `*_x86-setup.exe`, WiX `*_x86_en-US.msi`, standalone `*_x86-portable.exe` |
| `linux-amd64` | `ubuntu-24.04`, `gui/linux/Dockerfile` (Ubuntu 22.04, glibc 2.35) | `*_amd64.deb`, `*_amd64.AppImage`, `ttsvoice-speechd.py` |
| `linux-arm64` | `ubuntu-24.04-arm`, the same Dockerfile | `*_arm64.deb`, `*_aarch64.AppImage` |
| `macos-universal` | `macos-15` | `*_universal.dmg`, signed and notarized on `main`, ad-hoc signed otherwise |

Ceps builds only its voiceless flavor here: the full one bundles the voices,
which are not in its repo. ss-rs-ng's voice files are in its repo, so its
CLI and GUI ship with both Toms built in.

`cargo-tauri` is Tauri's own prebuilt binary at `TAURI_CLI_VERSION`
(`engine.yml`'s `env`), downloaded in seconds; `cargo install tauri-cli` took
~10 minutes of each GUI job whenever its cache missed.

Every GUI's `linux/Dockerfile` starts `FROM
ghcr.io/wagwan-piffting-blud/ttsbuild-gui-base:22.04`, built from
`docker/gui-base/Dockerfile` here: Ubuntu 22.04 with Tauri's build
dependencies, Rust stable (and the toolchains engines pin), `cargo-tauri` and
sccache, for amd64 and arm64. The `gui-base` workflow publishes it on every
change to that folder, every Monday for a new stable Rust, and by hand
(`gh workflow run gui-base -R wagwan-piffting-blud/ttsbuild`). Each Linux GUI
job used to build all of that itself, about a minute of every job.

The Linux GUI's Dockerfile has to compile in two BuildKit cache mounts,
`--mount=type=cache,id=<engine>-gui-target,target=/target` and
`target=/root/.cargo/registry`, which the job carries between runs in the
Actions cache (`reproducible-containers/buildkit-cache-dance`), so a push
recompiles what changed rather than all of Tauri. The `/target` mount's `id`
is the engine's own: without one BuildKit keys it by its path, and every
engine's GUI build on one host would share it. The job reads the id from the
Dockerfile. A new entry is saved when the GUI's `Cargo.lock`, its
`Cargo.toml`, the Dockerfile or the base image's digest changes (the ISO week,
for a Dockerfile not built on `gui-base`).

That cache holds dependencies only: a fresh checkout makes cargo compile the
engine's own crates again. With `sccache`, the job also hands the Docker build
the Actions cache's credentials as the BuildKit secrets `gha_token` and
`gha_url` (the GUI's `build_targets.ps1` passes them when it finds
`ACTIONS_RUNTIME_TOKEN` and `ACTIONS_RESULTS_URL`), and the Dockerfile runs
rustc through sccache. If sccache cannot reach its cache it does not start,
and the build compiles without it.

Two inputs are for builds that are slow to compile. loqng sets both: every one
of its targets compiled `crates/loqng-eng` (19.5 MB of translated Rust, ~95 s
alone, since split so that it takes ~7 s) and `crates/loqng-gen` (6.5 MB,
since dropped from its builds), so its one CLI job took ~22 min. VTNS and Ceps
set `sccache` for their GUIs' ~225 dependency crates, which the macOS job
compiles twice, once per slice of the universal app:

| Input | Effect |
|---|---|
| `parallel` | each Linux and Windows target builds in a job of its own; a `check` job then runs `-NoBuild -Check` over all of their binaries |
| `sccache` | rustc's output is cached by content in the Actions cache, so a push that leaves the engine alone does not compile it again (every CLI and GUI job, the Linux GUI's Docker build included) |

`gui_x86` adds the `windows-x86` GUI job; the GUI's `build_targets.ps1` has to
know that target first.

A repo's `build_targets.ps1` may define `Get-AppPrebuilt`, which returns a
binary built outside the script for a target, and that target is then not
built. loqng returns its profile-guided `windows-amd64` from `pgo.sh`.

Each engine repo needs these secrets:

| Secret | Value |
|---|---|
| `MACOS_CERT_P12` | the Developer ID Application identity exported as `.p12`, base64 |
| `MACOS_CERT_PASSWORD` | that `.p12`'s password |
| `APPLE_NOTARY_KEY_P8` | the App Store Connect API key that `NOTARY_KEY_ID` in its `build_macos.sh` names, base64 |
| `TAURI_SIGNING_PRIVATE_KEY` | the GUIs' update signing key, one for all five (its public half is in each `tauri.conf.json`) |
| `TAURI_SIGNING_PRIVATE_KEY_PASSWORD` | that key's password |

Without the last two a release still publishes, but installed GUIs do not see
it as an update.

After a green run on `main`, each engine's `build.yml` runs `caches.yml` from
here as a job of its own (it needs `actions: write`, which the build job does
not get). It deletes the repo's cache entries on `main` that the run neither
restored nor saved: Docker target caches under old keys, sccache objects of
crates that changed. GitHub would keep them until the repo's 10 GB cap and
then evict least recently used first; ss-rs-ng's live set alone is ~8 GB. The
work is `.github/scripts/drop_caches.sh`, which runs the same from a shell:
entries last used before the run was created (not its latest attempt's start,
or a re-run drops what its first attempt used), oldest first, four at a time,
at most 170 a run to stay under GitHub's 900 points a minute (a DELETE costs
5). It waits out a rate limit (HTTP 429) and goes on; a bigger backlog goes
over the next runs.

The workflow is called at `@main` while the scripts are pinned by each
engine's submodule commit, so a change to how a script is invoked has to keep
working with the pinned scripts until every engine's submodule is bumped.

## Changing the shared steps

Edit and push here, then bump every engine:

```sh
pwsh -File bump_engines.ps1 -DryRun     # where each engine is, and what would change
pwsh -File bump_engines.ps1             # commit the bump in each engine's repo
pwsh -File bump_engines.ps1 -Push       # and push it
```

Each bump is committed as `[skip ci] Bump ttsbuild to <sha> (<subject>)`,
the submodule's path alone, so it neither releases (every push to an
engine's `main` does) nor sweeps in anything else staged there; `-Ci` drops
the `[skip ci]`. `-Only loqng,ssrs` limits it to some engines, `-To <commit>`
pins another commit. It stops if this checkout has changes or commits not
yet pushed, which the engines could not fetch. An engine is skipped, with
the reason, when its `ttsbuild/` has changes of its own, its repo is not on
`main`, or, with `-Push`, it has unpushed commits other than bumps.

A new engine goes in `engines.ps1`, which `build_mac_all.ps1` reads too.

## One command line for every engine

Every engine's CLI takes the same basic form, next to its own options and any
older syntax it already had:

```sh
<engine> [--voice NAME] [--rate R] [--pitch P] [--volume V] "text"            # plays it
<engine> [--voice NAME] [--rate R] [--pitch P] [--volume V] "text" out.wav    # writes it
```

- `--rate` and `--pitch` go from -10 to 10 (0 the voice's own; rate 10 is
  three times as fast) and `--volume` from 0 to 100: the scales of the
  `--ttsvoice` protocol, so the CLI and the system voices sound the same.
  An engine without pitch control (ss-rs-ng) accepts `--pitch` and ignores
  it; one with a narrower speed range stops at its own limits.
- `-o FILE` (`-` for standard output) and `-f FILE` (`-` for standard input)
  work everywhere; a last word ending in `.wav` is the output file.
- With no output file the speech plays. `ttsvoice/cli.rs`, compiled into each
  CLI with `#[path]`, does that: PlaySound on Windows, `afplay` on macOS, the
  first of `pw-play`, `paplay` and `aplay` on Linux (so the static Linux
  binaries link no audio library). `$TTSVOICE_PLAYER` overrides the player.
- `engine --version` prints the release; `--check-update` says whether a
  newer one is out and `--update` puts it in place of the binary, checked
  against the release's `SHA256SUMS` (`calver/update.rs`, through the system's
  curl). The GUIs offer the same through an "Updates…" button, and look once
  a day at launch unless told not to (`calver/SPEC.md`).

## System voices (ttsvoice)

Every engine's CLI and GUI answer `--ttsvoice voices|speak|serve`
([`ttsvoice/PROTOCOL.md`](ttsvoice/PROTOCOL.md)), and three front ends turn
that into each OS's speech API without linking any engine code. The GUI
installers ship and register them, so each engine's voices, built in or found
on disk at install time, appear to every program that speaks through the
system:

| OS | Front end | Registered by |
|---|---|---|
| Windows | `ttsvoice/sapi/`: a SAPI 5 engine DLL, x64 and x86 | the NSIS and MSI installers (per machine: SAPI lists voices from HKLM only) |
| macOS 13+ | `ttsvoice/macos/`: an AVSpeechSynthesisProviderAudioUnit extension in the app | the app; macOS loads it only from a notarized app, so release builds |
| Linux | `ttsvoice/speechd/`: an `sd_generic` module for speech-dispatcher | the `.deb`; the AppImage and CLI by hand, `python3 ttsvoice-speechd.py install --user <exe>` |

`python3 -I ttsvoice/conformance.py -- <engine command>` checks an engine
against the protocol (`wine <exe>` and `qemu-<arch>-static <exe>` work too).
