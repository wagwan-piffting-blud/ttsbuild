# The image every engine's gui/linux/Dockerfile builds its .deb and AppImage
# in: Ubuntu 22.04, so the result runs on glibc 2.35 and newer (Ubuntu 22.04+,
# Debian 12+, Raspberry Pi OS bookworm+), with Tauri's build dependencies,
# rustup's stable toolchain, cargo-tauri and sccache. Each GUI build used to
# set all of this up itself, ~1 minute of every Linux GUI job in CI.
#
# Published as ghcr.io/wagwan-piffting-blud/ttsbuild-gui-base:22.04 (amd64 and
# arm64) by .github/workflows/gui-base.yml, on every change here and weekly for
# a new stable Rust and Ubuntu's updates. By hand:
#     docker build -t ttsbuild-gui-base:22.04 docker/gui-base

FROM ubuntu:22.04

LABEL org.opencontainers.image.source=https://github.com/wagwan-piffting-blud/ttsbuild
LABEL org.opencontainers.image.description="Ubuntu 22.04 with Tauri 2's Linux build dependencies, Rust, cargo-tauri and sccache"

# Speak plays through WebKit's <audio>, which is GStreamer: the AppImages carry
# the plugins (bundleMediaFramework), and the gstreamer linuxdeploy plugin
# needs patchelf.
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential ca-certificates curl wget file pkg-config \
        libwebkit2gtk-4.1-dev libxdo-dev libssl-dev libayatana-appindicator3-dev librsvg2-dev \
        xdg-utils \
        gstreamer1.0-plugins-base gstreamer1.0-plugins-good patchelf \
    && rm -rf /var/lib/apt/lists/*

RUN curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable
ENV PATH=/root/.cargo/bin:$PATH
# Toolchains an engine pins in its rust-toolchain.toml (vtpaul-rs), so its
# build finds them here; one not listed is installed by that build instead.
RUN rustup toolchain install 1.98.1 --profile minimal

# Tauri's own build, not `cargo install`: compiling it took CI ~10 minutes a
# run. It needs glibc 2.35 at most. Keep in step with TAURI_CLI_VERSION in
# .github/workflows/engine.yml.
ARG TAURI_CLI_VERSION=2.13.0
RUN curl -fsSL "https://github.com/tauri-apps/tauri/releases/download/tauri-cli-v${TAURI_CLI_VERSION}/cargo-tauri-$(uname -m)-unknown-linux-gnu.tgz" \
        | tar -xz -C /root/.cargo/bin cargo-tauri \
    && cargo tauri --version

# In CI, an engine's build_targets.ps1 hands the GUI build the Actions cache's
# credentials as the secrets gha_token and gha_url, and its Dockerfile runs
# rustc through this; without them, rustc runs as is. Keep in step with
# SCCACHE_VERSION in .github/workflows/engine.yml.
ARG SCCACHE_VERSION=v0.20.1
RUN v=$SCCACHE_VERSION a=$(uname -m) \
    && curl -fsSL "https://github.com/mozilla/sccache/releases/download/$v/sccache-$v-$a-unknown-linux-musl.tar.gz" \
        | tar -xz --strip-components=1 -C /root/.cargo/bin "sccache-$v-$a-unknown-linux-musl/sccache" \
    && sccache --version
