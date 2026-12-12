# Release versions (CalVer) and updates

Every push to an engine's `main` is a release. This is how it is numbered,
how each binary knows its own number, and how CLIs and GUIs move to a newer
one.

## The version

`YYYY.MM.DD` for the first release of a UTC day, then `YYYY.MM.DD.1`, `.2`,
and so on for later ones that day; at most 99 more a day. The git tag is the
version with a `v`: `v2026.12.12`, `v2026.12.12.1`. Versions sort by date,
then by that last number.

Some formats cannot hold it as written, so two others are derived from it:

| Form | Rule | `2026.12.12.1` | Where |
|---|---|---|---|
| CalVer | as above | `2026.12.12.1` | tags, `--version`, `--ttsvoice voices`, the GUIs' Updates dialog |
| semver | `YYYY.M.(DD*100+N)` | `2026.12.1201` | the GUIs' Tauri version: NSIS, .deb, AppImage, the macOS bundle, the updater's `latest.json` |
| MSI | `(YYYY-2000).M.(DD*100+N)` | `26.12.1201` | the .msi's ProductVersion, whose first two fields stop at 255 |

Both sort as the CalVer does, and neither has leading zeros (semver forbids
them). `calver.rs` converts between all three; `ci.py` computes them in CI.

A build made anywhere but a release run is no release: `dev` locally,
`YYYY.MM.DD-dev+<commit>` from a pull request's CI run. Neither updates
itself or offers to. A GUI built that way keeps `tauri.conf.json`'s `1.0.0`.

## How a binary gets it

`engine.yml`'s first job, `version`, runs `ci.py version`. On a release run it
creates the day's next free tag at the run's commit through the API, which
fails for a tag that exists, so two runs at once cannot take the same one; a
run that ends without a release deletes its tag again (`ci.py unreserve`).
Every build job then has:

| Variable | Value | Read by |
|---|---|---|
| `TTSBUILD_VERSION` | the CalVer, or the `-dev+` form | `calver.rs`, at compile time |
| `TTSBUILD_REPO` | `owner/repo` | `calver.rs`: where the CLI looks for releases |
| `TTSBUILD_ASSET` | set per target by `build_targets.common.ps1` and `build_macos.common.sh`: the dist file name | `calver.rs`: which asset is this binary |
| `TTSBUILD_TAURI_CONFIG` | `{"version":"<semver>","bundle":{"windows":{"wix":{"version":"<msi>"}}}}`, release runs only | each GUI's build, as an extra `cargo tauri build --config` |

The Tauri CLI does not read a `TAURI_CONFIG` variable for bundling, only
`--config`, so the GUI scripts pass it on (the Linux Dockerfile gets it as a
build argument).

Only executables include `calver.rs`. sccache hashes the values `option_env!`
reads, so a library that read `TTSBUILD_VERSION` would compile again on
every release; an engine library is handed the version at start instead
(`ttsvoice::set_version`).

## The files here

| File | What it is |
|---|---|
| `calver.rs` | `VERSION`, `REPO`, `ASSET` and `CalVer` (parse, compare, `tag()`, `semver()`, `msi()`); included with `#[path]` |
| `update.rs` | `--version`, `--check-update` and `--update` for a CLI; included with `#[path]` beside `calver.rs` |
| `gui_update.rs`, `updates.js` | the GUIs' updater: two Tauri commands and the Updates button and dialog, injected as the main window's initialization script |
| `ci.py` | `version`, `unreserve` and `publish` for `engine.yml` |

## CLI updates

`<engine> --version` prints the name and version. `--check-update` and
`--update` read the repo's latest release (the tag `github.com/<repo>/releases/latest`
redirects to) and compare it with their own. `--update` then downloads
`SHA256SUMS` and the binary named `TTSBUILD_ASSET` from that release,
checks the binary's hash, and puts it in place of the running one. On
Windows the old one becomes `<name>.old`, deleted by the next update.

Downloads go through the system's curl, which Windows 10 1803+, macOS and
Linux distributions all have, so the static binaries carry no TLS library.
Nothing runs unless asked. A binary in a folder its user cannot write
(`/usr/local/bin`, `Program Files`) needs `--update` run with the rights
to write there.

## GUI updates

Tauri's updater plugin. Each GUI's `tauri.conf.json` holds the public key and
its endpoint, `https://github.com/<repo>/releases/latest/download/latest.json`;
a voiceless build's `tauri.voiceless.json` points at `latest-voiceless.json`,
so each flavor updates to its own kind. The release job signs every
installer, AppImage and macOS app archive with the private key
(`TAURI_SIGNING_PRIVATE_KEY`, `TAURI_SIGNING_PRIVATE_KEY_PASSWORD`), and
`ci.py publish` writes the manifests:

| Installed as | `latest.json` entry | Update |
|---|---|---|
| NSIS `.exe` | `windows-<arch>-nsis` | in place, through the new installer (passive) |
| `.msi` | `windows-<arch>-msi` | in place, through the new .msi |
| macOS app | `darwin-<arch>-app`, `darwin-<arch>` | in place, from `<Product>_universal.app.tar.gz` |
| AppImage | `linux-<arch>-appimage` | in place |
| `.deb`, portable `.exe` | none | the dialog offers the release page instead |

The app learns how it was installed from the marker Tauri's bundler patches
into each bundle's binary; the portable `.exe` has it reset, so it reads as
none.

The check runs at launch, at most once a day, unless the Updates dialog's
checkbox turns it off, and on "Check Now". It only asks when a newer
release exists; installing restarts the app.

## Release assets

Every file carries a stable name, without its version, so a
`releases/latest/download/<name>` link never changes: `LoqDave_x64-setup.exe`,
`LoqDave_universal.dmg`, `dectalk-linux-amd64`. `ci.py publish` strips the
`_<version>` Tauri puts in its bundles' names before the upload.

## The signing key

One key pair serves all five GUIs. The public key is in each
`tauri.conf.json`; the private key and its password are secrets in each
engine repo. Losing the private key ends in-app updates for every copy
already installed: they accept nothing else.
