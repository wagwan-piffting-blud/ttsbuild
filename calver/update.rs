//! `--version`, `--check-update` and `--update` for every engine's CLI
//! (SPEC.md beside this file). The release is found and fetched with the
//! system's curl, which Windows 10 1803+, macOS and Linux distributions carry,
//! so the static binaries link no TLS library; the binary is checked against
//! the release's SHA256SUMS before it replaces this one. Nothing here runs
//! unless asked.
//!
//! Needs calver.rs as `mod calver` at the crate root beside it:
//!     #[path = ".../ttsbuild/calver/calver.rs"] mod calver;
//!     #[path = ".../ttsbuild/calver/update.rs"] mod update;
//!     if let Some(code) = update::handle("dectalk") { std::process::exit(code); }
//!
//! TTSBUILD_UPDATE_BASE replaces https://github.com/<repo> (tests).

#![allow(dead_code)]

use std::fs;
use std::io::Read;
use std::path::Path;
#[cfg(windows)]
use std::path::PathBuf;
use std::process::{Command, Stdio};

use crate::calver::{self, CalVer};

/// Handles a command line that is exactly `<exe> --version`,
/// `<exe> --check-update` or `<exe> --update`, and returns the exit code;
/// None for any other, which is the engine's own.
pub fn handle(name: &str) -> Option<i32> {
    let argv: Vec<_> = std::env::args_os().collect();
    if argv.len() != 2 {
        return None;
    }
    let install = match argv[1].to_str()? {
        "--version" => {
            println!("{name} {}", calver::VERSION);
            return Some(0);
        }
        "--check-update" => false,
        "--update" => true,
        _ => return None,
    };
    Some(match run(name, install) {
        Ok(msg) => {
            println!("{msg}");
            0
        }
        Err(e) => {
            eprintln!("{name}: {e}");
            1
        }
    })
}

fn run(name: &str, install: bool) -> Result<String, String> {
    let (Some(repo), Some(asset), Some(current)) = (calver::REPO, calver::ASSET, CalVer::current()) else {
        return Err(format!(
            "this build ({}) did not come from a release, so it has none to update from",
            calver::VERSION
        ));
    };
    let base = std::env::var("TTSBUILD_UPDATE_BASE").unwrap_or_else(|_| format!("https://github.com/{repo}"));

    // /releases/latest redirects to /releases/tag/<tag>
    let landed = curl(&base, &["-o", NULL, "-w", "%{url_effective}", &format!("{base}/releases/latest")])?;
    let landed = String::from_utf8_lossy(&landed);
    let tag = landed.trim().rsplit('/').next().unwrap_or("");
    let latest = CalVer::parse(tag).ok_or_else(|| format!("the latest release's tag, {tag:?}, is not a CalVer"))?;
    if latest <= current {
        return Ok(format!("{name} {current} is the latest release"));
    }
    let page = format!("{base}/releases/tag/{}", latest.tag());
    if !install {
        return Ok(format!("{name} {latest} is out; this is {current}.\n{page}\nRun {name} --update to install it."));
    }

    let exe = std::env::current_exe()
        .and_then(|p| p.canonicalize())
        .map_err(|e| format!("cannot find this executable: {e}"))?;
    let dir = exe.parent().ok_or("this executable has no folder")?.to_path_buf();
    let file = exe.file_name().ok_or("this executable has no name")?.to_string_lossy().into_owned();
    let dl = format!("{base}/releases/download/{}", latest.tag());

    let sums = curl(&base, &[&format!("{dl}/SHA256SUMS")])?;
    let want = String::from_utf8_lossy(&sums)
        .lines()
        .filter_map(|l| l.split_once(char::is_whitespace))
        .find(|(_, n)| n.trim_start().trim_start_matches('*') == asset)
        .map(|(h, _)| h.to_ascii_lowercase())
        .ok_or_else(|| format!("{asset} is not in the SHA256SUMS of {}", latest.tag()))?;

    let part = dir.join(format!(".{file}.{}.part", latest.tag()));
    let _ = fs::remove_file(&part);
    let fetched = curl(&base, &["-o", &part.to_string_lossy(), &format!("{dl}/{asset}")]).and_then(|_| {
        let got = sha256_file(&part).map_err(|e| format!("cannot read the download: {e}"))?;
        if got != want {
            return Err(format!("{asset} does not match SHA256SUMS ({got}, expected {want})"));
        }
        Ok(())
    });
    if let Err(e) = fetched {
        let _ = fs::remove_file(&part);
        return Err(e);
    }
    if let Err(e) = replace(&exe, &part) {
        let _ = fs::remove_file(&part);
        return Err(match e.kind() {
            std::io::ErrorKind::PermissionDenied => format!(
                "no permission to replace {}; run --update with the rights to write there \
                 (sudo, or an elevated prompt on Windows)",
                exe.display()
            ),
            _ => format!("cannot replace {}: {e}", exe.display()),
        });
    }
    Ok(format!("{name} {current} -> {latest}: {}", exe.display()))
}

const NULL: &str = if cfg!(windows) { "NUL" } else { "/dev/null" };

fn curl(base: &str, args: &[&str]) -> Result<Vec<u8>, String> {
    let mut cmd = Command::new("curl");
    cmd.args(["-fsSL", "--retry", "2", "--connect-timeout", "20"]);
    if base.starts_with("https://") {
        cmd.args(["--proto", "=https", "--proto-redir", "=https"]);
    }
    let out = cmd
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("cannot run curl, which updates need: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return Err(format!("curl {}: {}", args.last().unwrap_or(&""), err.trim()));
    }
    Ok(out.stdout)
}

/// The new binary takes this one's name. A running executable may be renamed
/// on every system, and on Unix even replaced in place; Windows keeps it open,
/// so it moves aside to <name>.old first, which the next update deletes.
fn replace(exe: &Path, new: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(exe)?.permissions().mode() | 0o111;
        fs::set_permissions(new, fs::Permissions::from_mode(mode))?;
        fs::rename(new, exe)
    }
    #[cfg(windows)]
    {
        let mut old: PathBuf = exe.into();
        old.as_mut_os_string().push(".old");
        let _ = fs::remove_file(&old);
        fs::rename(exe, &old)?;
        if let Err(e) = fs::rename(new, exe) {
            let _ = fs::rename(&old, exe);
            return Err(e);
        }
        let _ = fs::remove_file(&old);
        Ok(())
    }
}

pub fn sha256_file(p: &Path) -> std::io::Result<String> {
    let mut f = fs::File::open(p)?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(h.finish().iter().map(|b| format!("{b:02x}")).collect())
}

/// FIPS 180-4 SHA-256; small enough not to need a crate.
struct Sha256 {
    h: [u32; 8],
    block: [u8; 64],
    fill: usize,
    len: u64,
}

const K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

impl Sha256 {
    fn new() -> Self {
        Sha256 {
            h: [
                0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
            ],
            block: [0; 64],
            fill: 0,
            len: 0,
        }
    }

    fn update(&mut self, mut data: &[u8]) {
        self.len += data.len() as u64;
        while !data.is_empty() {
            let take = (64 - self.fill).min(data.len());
            self.block[self.fill..self.fill + take].copy_from_slice(&data[..take]);
            self.fill += take;
            data = &data[take..];
            if self.fill == 64 {
                self.compress();
                self.fill = 0;
            }
        }
    }

    fn finish(mut self) -> [u8; 32] {
        let bits = self.len.wrapping_mul(8);
        self.block[self.fill] = 0x80;
        self.fill += 1;
        if self.fill > 56 {
            self.block[self.fill..].fill(0);
            self.compress();
            self.fill = 0;
        }
        self.block[self.fill..56].fill(0);
        self.block[56..].copy_from_slice(&bits.to_be_bytes());
        self.compress();
        let mut out = [0u8; 32];
        for (o, v) in out.chunks_exact_mut(4).zip(self.h) {
            o.copy_from_slice(&v.to_be_bytes());
        }
        out
    }

    fn compress(&mut self) {
        let mut w = [0u32; 64];
        for (i, c) in self.block.chunks_exact(4).enumerate() {
            w[i] = u32::from_be_bytes([c[0], c[1], c[2], c[3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = self.h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ (!e & g);
            let t1 = h.wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (s, v) in self.h.iter_mut().zip([a, b, c, d, e, f, g, h]) {
            *s = s.wrapping_add(v);
        }
    }
}
