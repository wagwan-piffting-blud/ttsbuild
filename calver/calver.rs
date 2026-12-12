//! The engines' release versions, as SPEC.md beside this file describes:
//! `YYYY.MM.DD` for the first release of a UTC day, then `YYYY.MM.DD.1`,
//! `.2`, ...; tagged with a leading `v`. CI hands an executable its own at
//! build time; a build made anywhere else is "dev" and never updates itself.
//!
//! Executables include this with `#[path]` and nothing else; it needs no
//! crate of its own. Only executables should: each release changes VERSION,
//! and sccache then compiles anything that reads it again.

#![allow(dead_code)]

use std::cmp::Ordering;
use std::fmt;

/// This executable's release (`2026.12.12.1`), or `dev` outside the release
/// pipeline. A pull request's build carries `2026.12.12-dev+<commit>`, which
/// is no release either.
pub const VERSION: &str = match option_env!("TTSBUILD_VERSION") {
    Some(v) if !v.is_empty() => v,
    _ => "dev",
};

/// `owner/repo` that publishes this executable's releases.
pub const REPO: Option<&str> = match option_env!("TTSBUILD_REPO") {
    Some(v) if !v.is_empty() => Some(v),
    _ => None,
};

/// The release asset that is this executable (`dectalk-linux-amd64`).
pub const ASSET: Option<&str> = match option_env!("TTSBUILD_ASSET") {
    Some(v) if !v.is_empty() => Some(v),
    _ => None,
};

/// A release version.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct CalVer {
    pub year: u16,
    pub month: u8,
    pub day: u8,
    /// 0 for the day's first release, which the tag does not spell out.
    pub n: u16,
}

impl CalVer {
    /// This executable's own version; None for anything not released.
    pub fn current() -> Option<Self> {
        Self::parse(VERSION)
    }

    /// `2026.12.12`, `2026.12.12.1`, with or without a leading `v`.
    pub fn parse(s: &str) -> Option<Self> {
        let s = s.strip_prefix('v').unwrap_or(s);
        let mut it = s.split('.');
        let (y, m, d) = (it.next()?, it.next()?, it.next()?);
        let n = it.next();
        if it.next().is_some() || y.len() != 4 || m.len() != 2 || d.len() != 2 {
            return None;
        }
        let num = |t: &str| -> Option<u32> {
            if t.is_empty() || !t.bytes().all(|b| b.is_ascii_digit()) {
                None
            } else {
                t.parse().ok()
            }
        };
        CalVer {
            year: u16::try_from(num(y)?).ok()?,
            month: u8::try_from(num(m)?).ok()?,
            day: u8::try_from(num(d)?).ok()?,
            n: match n {
                // ".0" and leading zeros are not how the tags are written
                Some(t) if t.starts_with('0') => return None,
                Some(t) => u16::try_from(num(t)?).ok()?,
                None => 0,
            },
        }
        .valid()
    }

    /// At most 99 releases a day: N shares the last installer field with
    /// the day (`semver()`, `msi()`).
    fn valid(self) -> Option<Self> {
        let ok = (2000..=2255).contains(&self.year)
            && (1..=12).contains(&self.month)
            && (1..=31).contains(&self.day)
            && self.n <= 99;
        ok.then_some(self)
    }

    /// The git tag: `v2026.12.12`, `v2026.12.12.1`.
    pub fn tag(&self) -> String {
        format!("v{self}")
    }

    /// The three-number version an installer or app bundle needs:
    /// `YYYY.M.(DD*100+N)`, `2026.12.1201`. It sorts as the releases do and
    /// is valid semver (no leading zeros).
    pub fn semver(&self) -> String {
        format!("{}.{}.{}", self.year, self.month, self.day as u16 * 100 + self.n)
    }

    /// Windows Installer's ProductVersion, whose first two fields stop at
    /// 255: `(YYYY-2000).M.(DD*100+N)`, `26.12.1201`.
    pub fn msi(&self) -> String {
        format!("{}.{}.{}", self.year - 2000, self.month, self.day as u16 * 100 + self.n)
    }

    /// Back from `semver()`, for a version Tauri's updater reports.
    pub fn from_semver(s: &str) -> Option<Self> {
        let mut it = s.split('.');
        let (y, m, dn) = (it.next()?, it.next()?, it.next()?);
        if it.next().is_some() {
            return None;
        }
        let dn: u16 = dn.parse().ok()?;
        CalVer {
            year: y.parse().ok()?,
            month: m.parse().ok()?,
            day: u8::try_from(dn / 100).ok()?,
            n: dn % 100,
        }
        .valid()
    }
}

impl fmt::Display for CalVer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:04}.{:02}.{:02}", self.year, self.month, self.day)?;
        if self.n > 0 {
            write!(f, ".{}", self.n)?;
        }
        Ok(())
    }
}

impl Ord for CalVer {
    fn cmp(&self, o: &Self) -> Ordering {
        (self.year, self.month, self.day, self.n).cmp(&(o.year, o.month, o.day, o.n))
    }
}

impl PartialOrd for CalVer {
    fn partial_cmp(&self, o: &Self) -> Option<Ordering> {
        Some(self.cmp(o))
    }
}
