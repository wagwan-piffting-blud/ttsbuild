//! A SAPI 5 test client for ttsvoice's engine DLL, built for x86 and x64.
//!
//!     sapi_speak list [--user]
//!     sapi_speak speak <token> <out.wav> [--text T] [--rate R] [--volume V] [--xml] [--user]
//!     sapi_speak direct <token> <out.wav> [--text T] [--rate R] [--volume V] [--repeat N] [--abort-after BYTES]
//!                       [--pause-ms MS] [--user]
//!
//! <token> is any part of a voice token's id (ttsvoice-dectalk-paul). `speak`
//! goes through SpVoice into an SpStream; `direct` makes the engine from its
//! token and calls ISpTTSEngine::Speak with a site of its own, which logs
//! every event. In `direct`, --text is split at "|": a part "bm:NAME" is a
//! bookmark, "sil:MS" a silence, "spell:TEXT" spelled out, "rate:N" the
//! RateAdj of the parts after it, anything else text. --abort-after aborts
//! the first Speak once that many bytes are written; --pause-ms waits between
//! passes (time to kill the helper from outside); the WAV is the last.
//! --user lists the per-user (HKCU) Voices category instead of HKLM's.

use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, Ordering};

use windows::Win32::Foundation::{E_NOTIMPL, HGLOBAL};
use windows::Win32::Media::Audio::WAVEFORMATEX;
use windows::Win32::Media::Speech::{
    ISpDataKey, ISpEventSink_Impl, ISpObjectToken, ISpObjectTokenCategory, ISpStream, ISpTTSEngine, ISpTTSEngineSite,
    ISpTTSEngineSite_Impl, ISpVoice, SPEI_SENTENCE_BOUNDARY, SPEI_TTS_BOOKMARK, SPEI_WORD_BOUNDARY, SPEVENT,
    SPVA_Bookmark, SPVA_Silence, SPVA_Speak, SPVA_SpellOut, SPVES_ABORT, SPVSKIPTYPE, SPVTEXTFRAG, SpObjectTokenCategory,
    SpStream, SpVoice,
};
use windows::Win32::System::Com::StructuredStorage::{CreateStreamOnHGlobal, GetHGlobalFromStream};
use windows::Win32::System::Com::{CLSCTX_ALL, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoTaskMemFree, STREAM_SEEK_CUR};
use windows::Win32::System::Memory::{GlobalLock, GlobalUnlock};
use windows::core::{GUID, IUnknown, Interface, PCWSTR, Result, implement};

const SPDFID_WAVE_FORMAT_EX: GUID = GUID::from_u128(0xc31adbae_527f_4ff5_a230_f62bb61ff70c);
const SPF_IS_XML: u32 = 8;
const SPF_IS_NOT_XML: u32 = 16;

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn string(key: &ISpDataKey, name: Option<&str>) -> Option<String> {
    let n = name.map(wide);
    unsafe {
        let p = key.GetStringValue(n.as_ref().map_or(PCWSTR::null(), |n| PCWSTR(n.as_ptr()))).ok()?;
        let s = p.to_string().ok();
        CoTaskMemFree(Some(p.0 as *const _));
        s
    }
}

fn tokens(user: bool) -> Result<Vec<(String, ISpObjectToken)>> {
    let cat: ISpObjectTokenCategory = unsafe { CoCreateInstance(&SpObjectTokenCategory, None, CLSCTX_ALL)? };
    let id = if user { r"HKEY_CURRENT_USER\SOFTWARE\Microsoft\Speech\Voices" } else { r"HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Speech\Voices" };
    let id = wide(id);
    let mut out = Vec::new();
    unsafe {
        cat.SetId(PCWSTR(id.as_ptr()), false)?;
        let e = cat.EnumTokens(PCWSTR::null(), PCWSTR::null())?;
        let mut n = 0u32;
        e.GetCount(&mut n)?;
        for i in 0..n {
            let t = e.Item(i)?;
            let p = t.GetId()?;
            let id = p.to_string().unwrap_or_default();
            CoTaskMemFree(Some(p.0 as *const _));
            out.push((id, t));
        }
    }
    Ok(out)
}

fn find(user: bool, part: &str) -> ISpObjectToken {
    let part = part.to_lowercase();
    let all = tokens(user).expect("enumerate voices");
    match all.into_iter().find(|(id, _)| id.to_lowercase().contains(&part)) {
        Some((_, t)) => t,
        None => {
            eprintln!("no voice token matches {part}");
            std::process::exit(1);
        }
    }
}

fn sample_rate(t: &ISpObjectToken) -> u32 {
    string(t, Some("TtsvoiceSampleRate")).and_then(|s| s.parse().ok()).unwrap_or(22050)
}

fn wav(pcm: &[u8], rate: u32) -> Vec<u8> {
    let mut v = Vec::with_capacity(44 + pcm.len());
    v.extend_from_slice(b"RIFF");
    v.extend_from_slice(&(36 + pcm.len() as u32).to_le_bytes());
    v.extend_from_slice(b"WAVEfmt ");
    for x in [16u32, 1 | 1 << 16, rate, rate * 2, 2 | 16 << 16] {
        v.extend_from_slice(&x.to_le_bytes());
    }
    v.extend_from_slice(b"data");
    v.extend_from_slice(&(pcm.len() as u32).to_le_bytes());
    v.extend_from_slice(pcm);
    v
}

fn format(rate: u32) -> WAVEFORMATEX {
    WAVEFORMATEX { wFormatTag: 1, nChannels: 1, nSamplesPerSec: rate, nAvgBytesPerSec: rate * 2, nBlockAlign: 2, wBitsPerSample: 16, cbSize: 0 }
}

fn via_voice(t: &ISpObjectToken, text: &str, rate: i32, volume: u16, xml: bool) -> Result<(Vec<u8>, u32)> {
    let sr = sample_rate(t);
    let wfx = format(sr);
    unsafe {
        let mem = CreateStreamOnHGlobal(HGLOBAL::default(), true)?;
        // Wine's SpStream has no BindToFile; a base stream works everywhere.
        let stream: ISpStream = CoCreateInstance(&SpStream, None, CLSCTX_ALL)?;
        stream.SetBaseStream(&mem, &SPDFID_WAVE_FORMAT_EX, &wfx)?;
        let voice: ISpVoice = CoCreateInstance(&SpVoice, None, CLSCTX_ALL)?;
        voice.SetVoice(t)?;
        voice.SetOutput(&stream, true)?;
        voice.SetRate(rate)?;
        voice.SetVolume(volume)?;
        let w = wide(text);
        voice.Speak(PCWSTR(w.as_ptr()), if xml { SPF_IS_XML } else { SPF_IS_NOT_XML }, None)?;
        let mut size = 0u64;
        mem.Seek(0, STREAM_SEEK_CUR, Some(&mut size))?;
        let h = GetHGlobalFromStream(&mem)?;
        let p = GlobalLock(h) as *const u8;
        let pcm = std::slice::from_raw_parts(p, size as usize).to_vec();
        let _ = GlobalUnlock(h);
        Ok((pcm, sr))
    }
}

#[implement(ISpTTSEngineSite)]
struct Site {
    audio: Mutex<Vec<u8>>,
    events: Mutex<Vec<String>>,
    abort_after: AtomicU32,
    rate: i32,
    volume: u16,
}

impl ISpEventSink_Impl for Site_Impl {
    fn AddEvents(&self, events: *const SPEVENT, n: u32) -> Result<()> {
        let list = unsafe { std::slice::from_raw_parts(events, n as usize) };
        let mut log = self.events.lock().unwrap();
        for e in list {
            let id = e._bitfield & 0xffff;
            let name = match id {
                x if x == SPEI_TTS_BOOKMARK.0 => {
                    let s = unsafe { PCWSTR(e.lParam.0 as *const u16).to_string() }.unwrap_or_default();
                    format!("bookmark {s:?} ({})", e.wParam.0 as isize)
                }
                x if x == SPEI_WORD_BOUNDARY.0 => format!("word {}+{}", e.lParam.0, e.wParam.0),
                x if x == SPEI_SENTENCE_BOUNDARY.0 => format!("sentence {}+{}", e.lParam.0, e.wParam.0),
                x => format!("event {x}"),
            };
            log.push(format!("{name} @ {}", e.ullAudioStreamOffset));
        }
        Ok(())
    }

    fn GetEventInterest(&self, interest: *mut u64) -> Result<()> {
        unsafe {
            *interest = 1 << SPEI_TTS_BOOKMARK.0 | 1 << SPEI_WORD_BOUNDARY.0 | 1 << SPEI_SENTENCE_BOUNDARY.0;
        }
        Ok(())
    }
}

impl ISpTTSEngineSite_Impl for Site_Impl {
    fn GetActions(&self) -> u32 {
        let limit = self.abort_after.load(Ordering::SeqCst);
        if limit > 0 && self.audio.lock().unwrap().len() as u32 >= limit { SPVES_ABORT.0 as u32 } else { 0 }
    }

    fn Write(&self, buf: *const core::ffi::c_void, cb: u32) -> Result<u32> {
        let data = unsafe { std::slice::from_raw_parts(buf as *const u8, cb as usize) };
        self.audio.lock().unwrap().extend_from_slice(data);
        Ok(cb)
    }

    fn GetRate(&self) -> Result<i32> {
        Ok(self.rate)
    }

    fn GetVolume(&self) -> Result<u16> {
        Ok(self.volume)
    }

    fn GetSkipInfo(&self, _kind: *mut SPVSKIPTYPE, _n: *mut i32) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn CompleteSkip(&self, _n: i32) -> Result<()> {
        Ok(())
    }
}

/// The fragment list for `text` (see the header); `units` must outlive it.
fn fragments(text: &str, units: &mut Vec<u16>) -> Vec<SPVTEXTFRAG> {
    units.clear();
    units.extend(text.encode_utf16());
    let mut frags = Vec::new();
    let mut pos = 0usize;
    let mut rate_adj = 0;
    for part in text.split('|') {
        let len = part.encode_utf16().count();
        let mut f = SPVTEXTFRAG::default();
        f.State.Volume = 100;
        f.State.RateAdj = rate_adj;
        let (action, skip) = if let Some(n) = part.strip_prefix("rate:") {
            rate_adj = n.trim().parse().unwrap_or(0);
            pos += len + 1;
            continue;
        } else if let Some(ms) = part.strip_prefix("sil:") {
            f.State.SilenceMSecs = ms.trim().parse().unwrap_or(0);
            (SPVA_Silence, 4)
        } else if part.starts_with("bm:") {
            (SPVA_Bookmark, 3)
        } else if part.starts_with("spell:") {
            (SPVA_SpellOut, 6)
        } else {
            (SPVA_Speak, 0)
        };
        f.State.eAction = action;
        f.pTextStart = PCWSTR(unsafe { units.as_ptr().add(pos + skip) });
        f.ulTextLen = (len - skip) as u32;
        f.ulTextSrcOffset = (pos + skip) as u32;
        frags.push(f);
        pos += len + 1;
    }
    let base = frags.as_mut_ptr();
    let n = frags.len();
    for (i, f) in frags.iter_mut().enumerate().take(n.saturating_sub(1)) {
        f.pNext = unsafe { base.add(i + 1) };
    }
    frags
}

fn direct(t: &ISpObjectToken, text: &str, rate: i32, volume: u16, repeat: u32, abort_after: u32, pause_ms: u64) -> Result<(Vec<u8>, u32)> {
    unsafe {
        let mut p = std::ptr::null_mut();
        t.CreateInstance(None::<&IUnknown>, CLSCTX_ALL.0, &ISpTTSEngine::IID, &mut p)?;
        let engine = ISpTTSEngine::from_raw(p);
        let mut fmt = GUID::zeroed();
        let mut wfx: *mut WAVEFORMATEX = std::ptr::null_mut();
        engine.GetOutputFormat(&SPDFID_WAVE_FORMAT_EX, std::ptr::null(), &mut fmt, &mut wfx)?;
        let sr = (*wfx).nSamplesPerSec;
        let mut units = Vec::new();
        let frags = fragments(text, &mut units);
        let mut last = Vec::new();
        for pass in 0..repeat.max(1) {
            if pass > 0 && pause_ms > 0 {
                println!("pausing {pause_ms} ms");
                std::thread::sleep(std::time::Duration::from_millis(pause_ms));
            }
            let site = Site {
                audio: Mutex::new(Vec::new()),
                events: Mutex::new(Vec::new()),
                abort_after: AtomicU32::new(if pass == 0 { abort_after } else { 0 }),
                rate,
                volume,
            };
            let site: ISpTTSEngineSite = site.into();
            let t0 = std::time::Instant::now();
            engine.Speak(0, &fmt, wfx, frags.as_ptr(), &site)?;
            let inner = site.cast_object_ref::<Site>()?;
            let audio = inner.audio.lock().unwrap().clone();
            println!("pass {pass}: {} bytes in {:.0} ms", audio.len(), t0.elapsed().as_secs_f64() * 1000.0);
            for e in inner.events.lock().unwrap().iter() {
                println!("    {e}");
            }
            last = audio;
        }
        CoTaskMemFree(Some(wfx as *const _));
        Ok((last, sr))
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let flag = |name: &str| args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned();
    let has = |name: &str| args.iter().any(|a| a == name);
    let user = has("--user");
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
    }
    match args.first().map(String::as_str) {
        Some("list") => {
            for (id, t) in tokens(user).expect("enumerate voices") {
                let a = unsafe { t.OpenKey(windows::core::w!("Attributes")) }.ok();
                let attr = |n: &str| a.as_ref().and_then(|a| string(a, Some(n))).unwrap_or_default();
                println!(
                    "{id}\n    {:?}: Name={:?} Gender={} Age={} Language={} Vendor={:?}",
                    string(&t, None).unwrap_or_default(),
                    attr("Name"),
                    attr("Gender"),
                    attr("Age"),
                    attr("Language"),
                    attr("Vendor")
                );
                if let Some(v) = string(&t, Some("TtsvoiceVoice")) {
                    println!("    TtsvoiceVoice={v}");
                }
                if let Some(h) = string(&t, Some("TtsvoiceHelper")) {
                    println!("    TtsvoiceHelper={h}");
                }
            }
        }
        Some(mode @ ("speak" | "direct")) if args.len() >= 3 => {
            let t = find(user, &args[1]);
            let text = flag("--text").unwrap_or_else(|| "Hello, this is a test of the system voice.".into());
            let rate = flag("--rate").and_then(|s| s.parse().ok()).unwrap_or(0);
            let volume = flag("--volume").and_then(|s| s.parse().ok()).unwrap_or(100);
            let r = if mode == "speak" {
                via_voice(&t, &text, rate, volume, has("--xml"))
            } else {
                let repeat = flag("--repeat").and_then(|s| s.parse().ok()).unwrap_or(1);
                let abort = flag("--abort-after").and_then(|s| s.parse().ok()).unwrap_or(0);
                let pause = flag("--pause-ms").and_then(|s| s.parse().ok()).unwrap_or(0);
                direct(&t, &text, rate, volume, repeat, abort, pause)
            };
            match r {
                Ok((pcm, sr)) => {
                    std::fs::write(&args[2], wav(&pcm, sr)).expect("write the WAV");
                    println!("{}: {} bytes, {:.2} s at {sr} Hz", args[2], pcm.len(), pcm.len() as f64 / 2.0 / sr as f64);
                }
                Err(e) => {
                    eprintln!("{mode} failed: {e}");
                    std::process::exit(1);
                }
            }
        }
        _ => {
            eprintln!("usage: sapi_speak list [--user] | speak|direct <token> <out.wav> [options]");
            std::process::exit(2);
        }
    }
}
