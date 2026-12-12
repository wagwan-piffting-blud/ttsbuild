//! Updates for every engine's GUI (SPEC.md beside this file), through Tauri's
//! updater plugin: the release's latest.json names each installer with its
//! minisign signature, and an installed copy (NSIS, MSI, the macOS app, an
//! AppImage) downloads, checks and runs the new one. A copy that cannot
//! replace itself (a .deb, the portable .exe) is told where the new release
//! is instead.
//!
//! The GUI's main.rs needs, beside `mod calver` (calver.rs) at its root:
//!     #[path = ".../ttsbuild/calver/gui_update.rs"] mod gui_update;
//!     .plugin(tauri_plugin_updater::Builder::new().build())
//!     .invoke_handler(tauri::generate_handler![..., gui_update::update_info, gui_update::update_check])
//! and SCRIPT as its main window's initialization_script: the script adds an
//! "Updates…" button beside the page's #defaultsBtn, with a dialog holding the
//! version, the daily check at launch and "Check Now".

use tauri::utils::config::BundleType;
use tauri::{AppHandle, Manager};
use tauri_plugin_dialog::{DialogExt, MessageDialogBuilder, MessageDialogButtons, MessageDialogKind};
use tauri_plugin_updater::UpdaterExt;

use crate::calver::{self, CalVer};

pub const SCRIPT: &str = include_str!("updates.js");

#[derive(serde::Serialize)]
pub struct Info {
    name: String,
    version: &'static str,
    /// A release build, which can look for newer releases.
    release: bool,
    /// This copy can replace itself.
    install: bool,
}

#[tauri::command]
pub fn update_info(app: AppHandle) -> Info {
    Info {
        name: app.package_info().name.clone(),
        version: calver::VERSION,
        release: CalVer::current().is_some(),
        install: installs_itself(),
    }
}

/// Looks for a newer release and offers to install it, or to open its page
/// where this copy cannot replace itself. Returns a line for the Updates
/// dialog's status; asks in a dialog of its own only when there is a release
/// to act on.
#[tauri::command]
pub async fn update_check(app: AppHandle) -> Result<String, String> {
    let name = app.package_info().name.clone();
    let Some(current) = CalVer::current() else {
        return Ok(format!("{name} {} is not a release build and does not update itself.", calver::VERSION));
    };
    let install = installs_itself();
    let mut builder = app.updater_builder();
    if !install {
        // any installer's entry tells the version; this copy installs none
        builder = builder.target(notify_target());
    }
    let found = match builder.build() {
        Ok(u) => u.check().await,
        Err(e) => Err(e),
    };
    let update = match found {
        Ok(Some(u)) => u,
        Ok(None) => return Ok(format!("{name} {current} is the latest release.")),
        // the endpoint answered without a manifest: no release carries one for this build
        Err(tauri_plugin_updater::Error::ReleaseNotFound) => {
            let page = calver::REPO.map(|r| format!(" Releases: https://github.com/{r}/releases")).unwrap_or_default();
            return Ok(format!("No release publishes updates for this build of {name} {current}.{page}"));
        }
        Err(e) => return Err(format!("Could not check for updates: {e}")),
    };
    let latest = CalVer::from_semver(&update.version).map_or_else(|| update.version.clone(), |v| v.to_string());
    let out = format!("{name} {latest} is out; this is {current}.");

    if !install {
        let page = update.raw_json.get("page").and_then(|p| p.as_str()).unwrap_or_default().to_owned();
        let text = format!(
            "{out}\n\nThis copy cannot replace itself (it came as a .deb, or is the portable .exe); \
             the new one is on the release page."
        );
        if ask(&app, &text, "Open Release Page").await && !page.is_empty() {
            open(&page);
        }
        return Ok(out);
    }

    let text = format!("{out}\n\nInstall it now? {name} restarts when it is done.");
    if !ask(&app, &text, "Install and Restart").await {
        return Ok(out);
    }
    if let Err(e) = update.download_and_install(|_, _| {}, || {}).await {
        let msg = format!("The update to {latest} failed: {e}");
        tell(&app, &msg, MessageDialogKind::Error).await;
        return Err(msg);
    }
    app.restart();
}

fn installs_itself() -> bool {
    match tauri::utils::platform::bundle_type() {
        Some(BundleType::Nsis | BundleType::Msi | BundleType::App) => true,
        // the AppImage runtime sets APPIMAGE to the file the updater replaces
        Some(BundleType::AppImage) => std::env::var_os("APPIMAGE").is_some(),
        _ => false,
    }
}

fn notify_target() -> String {
    let arch = match std::env::consts::ARCH {
        "x86" => "i686",
        a => a,
    };
    if cfg!(windows) {
        format!("windows-{arch}-nsis")
    } else {
        format!("linux-{arch}-appimage")
    }
}

fn dialog(app: &AppHandle, text: &str) -> MessageDialogBuilder<tauri::Wry> {
    let mut d = app.dialog().message(text).title(app.package_info().name.clone());
    if let Some(w) = app.get_webview_window("main") {
        d = d.parent(&w);
    }
    d
}

async fn ask(app: &AppHandle, text: &str, yes: &str) -> bool {
    let d = dialog(app, text)
        .kind(MessageDialogKind::Info)
        .buttons(MessageDialogButtons::OkCancelCustom(yes.into(), "Later".into()));
    tauri::async_runtime::spawn_blocking(move || d.blocking_show()).await.unwrap_or(false)
}

async fn tell(app: &AppHandle, text: &str, kind: MessageDialogKind) {
    let d = dialog(app, text).kind(kind);
    let _ = tauri::async_runtime::spawn_blocking(move || d.blocking_show()).await;
}

fn open(url: &str) {
    use std::process::Command;
    #[cfg(windows)]
    let _ = Command::new("explorer").arg(url).spawn();
    #[cfg(target_os = "macos")]
    let _ = Command::new("open").arg(url).spawn();
    #[cfg(all(unix, not(target_os = "macos")))]
    let _ = Command::new("xdg-open").arg(url).spawn();
}
