//! What every engine's CLI shares, compiled into each one's binary with
//! `#[path = "<to the repo's ttsbuild>/ttsvoice/cli.rs"] mod cli;`:
//!
//! - `trailing_out`: `engine "text" out.wav` writes out.wav, as the last word
//!   names an audio file;
//! - `play_wav`: with no output file the CLI plays the audio. Windows plays it
//!   with PlaySound from memory; macOS with afplay; Linux with the first of
//!   pw-play, paplay and aplay, so the static Linux binaries link no audio
//!   library. $TTSVOICE_PLAYER, a command and its arguments, replaces those
//!   anywhere: the WAV file's path is appended to it.
//!
//! The rate, pitch and volume scales are the `--ttsvoice` protocol's
//! (PROTOCOL.md): rate and pitch -10 to 10, volume 0 to 100.

#![allow(dead_code)]

use std::path::Path;

/// Extensions that make the last word of the text the output file instead.
const AUDIO_EXTS: [&str; 7] = ["wav", "wave", "au", "snd", "pcm", "raw", "aiff"];

/// Takes the last of `words` as the output file when it names an audio file
/// (one word, an audio extension) and text remains: other words, or text
/// that comes from elsewhere (`text_elsewhere`: -f, stdin).
pub fn trailing_out(words: &mut Vec<String>, text_elsewhere: bool) -> Option<String> {
    let last = words.last()?;
    if last.chars().any(char::is_whitespace) {
        return None;
    }
    let ext = Path::new(last).extension()?.to_str()?.to_ascii_lowercase();
    if !AUDIO_EXTS.contains(&ext.as_str()) || (words.len() < 2 && !text_elsewhere) {
        return None;
    }
    words.pop()
}

/// The protocol's rate as a speed factor: 3^(rate/10), so 10 is three times
/// as fast and -10 a third.
pub fn rate_factor(rate: f64) -> f64 {
    3f64.powf(rate.clamp(-10.0, 10.0) / 10.0)
}

/// The protocol's pitch as a factor on the base pitch: 2^(pitch/20), half an
/// octave either way.
pub fn pitch_factor(pitch: f64) -> f64 {
    2f64.powf(pitch.clamp(-10.0, 10.0) / 20.0)
}

/// Whether a --rate or --pitch value is on the protocol's scale, for a CLI
/// whose older flag of that name took another scale (Hz, a percentage).
pub fn on_scale(v: f64) -> bool {
    (-10.0..=10.0).contains(&v)
}

/// Scales 16-bit little-endian samples by volume/100, rounding to nearest
/// and saturating.
pub fn apply_volume(pcm: &mut [u8], volume: f64) {
    let g = volume.clamp(0.0, 100.0) / 100.0;
    if g == 1.0 {
        return;
    }
    for s in pcm.chunks_exact_mut(2) {
        let v = (i16::from_le_bytes([s[0], s[1]]) as f64 * g).round();
        s.copy_from_slice(&(v.clamp(-32768.0, 32767.0) as i16).to_le_bytes());
    }
}

/// A RIFF WAVE file of 16-bit mono PCM.
pub fn wav(pcm: &[u8], rate: u32) -> Vec<u8> {
    let n = pcm.len() as u32;
    let mut w = Vec::with_capacity(44 + pcm.len());
    w.extend_from_slice(b"RIFF");
    w.extend_from_slice(&(36 + n).to_le_bytes());
    w.extend_from_slice(b"WAVEfmt ");
    w.extend_from_slice(&16u32.to_le_bytes());
    w.extend_from_slice(&1u16.to_le_bytes());
    w.extend_from_slice(&1u16.to_le_bytes());
    w.extend_from_slice(&rate.to_le_bytes());
    w.extend_from_slice(&(rate * 2).to_le_bytes());
    w.extend_from_slice(&2u16.to_le_bytes());
    w.extend_from_slice(&16u16.to_le_bytes());
    w.extend_from_slice(b"data");
    w.extend_from_slice(&n.to_le_bytes());
    w.extend_from_slice(pcm);
    w
}

/// Plays a WAV file held in memory and returns when it has finished.
pub fn play_wav(wav: &[u8]) -> Result<(), String> {
    match std::env::var("TTSVOICE_PLAYER") {
        Ok(p) if !p.trim().is_empty() => {
            let mut words = p.split_whitespace().map(String::from);
            let cmd = words.next().unwrap_or_default();
            let args: Vec<String> = words.collect();
            with_file(wav, |path| run(&cmd, &args, path).unwrap_or_else(|| Err(format!("cannot run {cmd}"))))
        }
        _ => imp::play(wav),
    }
}

/// Writes `wav` to a temporary file for `f`, then removes it.
fn with_file(wav: &[u8], f: impl FnOnce(&Path) -> Result<(), String>) -> Result<(), String> {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    let path = std::env::temp_dir().join(format!("ttsvoice-{}-{nanos}.wav", std::process::id()));
    std::fs::write(&path, wav).map_err(|e| format!("cannot write {}: {e}", path.display()))?;
    let r = f(&path);
    let _ = std::fs::remove_file(&path);
    r
}

/// Runs a player on `path`; None when it is not installed.
fn run(cmd: &str, args: &[String], path: &Path) -> Option<Result<(), String>> {
    use std::process::{Command, Stdio};
    match Command::new(cmd).args(args).arg(path).stdin(Stdio::null()).status() {
        Ok(s) if s.success() => Some(Ok(())),
        Ok(s) => Some(Err(format!("{cmd} could not play the audio ({s})"))),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => Some(Err(format!("cannot run {cmd}: {e}"))),
    }
}

#[cfg(windows)]
mod imp {
    // `unsafe extern`: the engines build as edition 2021 and 2024 both
    #[link(name = "winmm")]
    unsafe extern "system" {
        fn PlaySoundW(sound: *const u16, hmod: *mut core::ffi::c_void, flags: u32) -> i32;
    }

    pub fn play(wav: &[u8]) -> Result<(), String> {
        // SND_SYNC | SND_NODEFAULT | SND_MEMORY
        if unsafe { PlaySoundW(wav.as_ptr() as *const u16, std::ptr::null_mut(), 0x0006) } != 0 {
            Ok(())
        } else {
            Err("Windows could not play the audio (no output device?); give an output file instead".into())
        }
    }
}

#[cfg(not(windows))]
mod imp {
    const PLAYERS: &[(&str, &[&str])] = if cfg!(target_os = "macos") {
        &[("afplay", &[])]
    } else {
        &[("pw-play", &[]), ("paplay", &[]), ("aplay", &["-q"])]
    };

    pub fn play(wav: &[u8]) -> Result<(), String> {
        super::with_file(wav, |path| {
            for (cmd, args) in PLAYERS {
                let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
                if let Some(r) = super::run(cmd, &args, path) {
                    return r;
                }
            }
            Err(if cfg!(target_os = "macos") {
                "cannot play: afplay is missing; give an output file instead".into()
            } else {
                "cannot play: none of pw-play (PipeWire), paplay (PulseAudio) or aplay (ALSA) is installed; \
                 give an output file instead, or set TTSVOICE_PLAYER"
                    .into()
            })
        })
    }
}
