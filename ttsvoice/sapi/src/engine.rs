//! The TTS engine object SAPI makes from a voice token. Each object runs one
//! `<helper> --ttsvoice serve`, started when it gets its token and again
//! whenever it has died, and sends it one request per text fragment.

use std::panic::{self, AssertUnwindSafe};
use std::sync::Mutex;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{E_FAIL, E_OUTOFMEMORY, E_POINTER, LPARAM, WPARAM};
use windows::Win32::Media::Audio::WAVEFORMATEX;
use windows::Win32::Media::Speech::{
    ISpObjectToken, ISpObjectWithToken, ISpObjectWithToken_Impl, ISpTTSEngine, ISpTTSEngine_Impl, ISpTTSEngineSite,
    SPEI_SENTENCE_BOUNDARY, SPEI_TTS_BOOKMARK, SPEI_WORD_BOUNDARY, SPET_LPARAM_IS_STRING, SPET_LPARAM_IS_UNDEFINED,
    SPEVENT, SPEVENTENUM, SPEVENTLPARAMTYPE, SPVA_Bookmark, SPVA_Pronounce, SPVA_Silence, SPVA_Speak, SPVA_SpellOut,
    SPVES_ABORT, SPVES_RATE, SPVES_SKIP, SPVES_VOLUME, SPVSKIPTYPE, SPVTEXTFRAG,
};
use windows::Win32::System::Com::{CoTaskMemAlloc, CoTaskMemFree};
use windows::core::{GUID, HRESULT, PCWSTR, Ref, Result, implement};

use crate::helper::{Child, Frame, Frames};
use crate::{OBJECTS, log, wide};

pub const SPDFID_WAVE_FORMAT_EX: GUID = GUID::from_u128(0xc31adbae_527f_4ff5_a230_f62bb61ff70c);
const SPERR_UNINITIALIZED: HRESULT = HRESULT(0x8004_5001u32 as i32);
/// How long a reply cut short by an abort may take to finish before its
/// helper is killed and started again.
const DRAIN: Duration = Duration::from_millis(400);
/// How often a wait for the helper looks at the site's actions.
const POLL: Duration = Duration::from_millis(15);

#[derive(Clone)]
struct Voice {
    helper: String,
    id: String,
    voices: Vec<String>,
    sample_rate: u32,
}

struct Token(ISpObjectToken);
// SAPI's tokens are free-threaded.
unsafe impl Send for Token {}

struct Session {
    // dropped first, so the reader thread in `frames` sees the pipe close
    child: Child,
    frames: Frames,
    /// A reply is still coming.
    busy: bool,
}

impl Session {
    fn start(v: &Voice) -> Option<Session> {
        let mut args = vec!["--ttsvoice".to_string(), "serve".to_string()];
        for d in &v.voices {
            args.push("--voices".into());
            args.push(d.clone());
        }
        let mut child = match Child::spawn(&v.helper, &args) {
            Ok(c) => c,
            Err(e) => {
                log(&format!("cannot start {}: {e}", v.helper));
                return None;
            }
        };
        let frames = child.frames()?;
        Some(Session { child, frames, busy: false })
    }

    fn request(&mut self, voice: &str, rate: i32, pitch: i32, text: &str) -> bool {
        let mut msg = format!("speak {voice} {rate} {pitch} 100 {}\n", text.len()).into_bytes();
        msg.extend_from_slice(text.as_bytes());
        self.busy = true;
        self.child.write_all(&msg)
    }
}

#[implement(ISpTTSEngine, ISpObjectWithToken)]
pub struct Engine {
    token: Mutex<Option<Token>>,
    voice: Mutex<Option<Voice>>,
    session: Mutex<Option<Session>>,
}

impl Engine {
    pub fn new() -> Engine {
        OBJECTS.fetch_add(1, Ordering::SeqCst);
        Engine { token: Mutex::new(None), voice: Mutex::new(None), session: Mutex::new(None) }
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        if let Ok(mut s) = self.session.lock() {
            if let Some(s) = s.as_mut() {
                s.child.write_all(b"quit\n");
            }
            s.take();
        }
        OBJECTS.fetch_sub(1, Ordering::SeqCst);
    }
}

fn token_string(t: &ISpObjectToken, name: &str) -> Option<String> {
    let n = wide(name);
    unsafe {
        let p = t.GetStringValue(PCWSTR(n.as_ptr())).ok()?;
        let s = p.to_string().ok();
        CoTaskMemFree(Some(p.0 as *const _));
        s
    }
}

impl ISpObjectWithToken_Impl for Engine_Impl {
    fn SetObjectToken(&self, ptoken: Ref<ISpObjectToken>) -> Result<()> {
        let t = ptoken.ok()?;
        let helper = token_string(t, "TtsvoiceHelper").ok_or(windows::core::Error::from(E_FAIL))?;
        let id = token_string(t, "TtsvoiceVoice").ok_or(windows::core::Error::from(E_FAIL))?;
        let sample_rate = token_string(t, "TtsvoiceSampleRate").and_then(|s| s.parse().ok()).unwrap_or(22050);
        let voices = (0..).map_while(|i| token_string(t, &format!("TtsvoiceVoices{i}"))).collect();
        let v = Voice { helper, id, voices, sample_rate };
        // started now, the helper is ready by the first Speak
        *self.session.lock().unwrap() = Session::start(&v);
        *self.voice.lock().unwrap() = Some(v);
        *self.token.lock().unwrap() = Some(Token(t.clone()));
        Ok(())
    }

    fn GetObjectToken(&self) -> Result<ISpObjectToken> {
        self.token.lock().unwrap().as_ref().map(|t| t.0.clone()).ok_or_else(|| SPERR_UNINITIALIZED.into())
    }
}

impl ISpTTSEngine_Impl for Engine_Impl {
    fn Speak(
        &self,
        _flags: u32,
        _format_id: *const GUID,
        _format: *const WAVEFORMATEX,
        frags: *const SPVTEXTFRAG,
        site: Ref<ISpTTSEngineSite>,
    ) -> Result<()> {
        let site = site.ok()?;
        let voice = self.voice.lock().unwrap().clone().ok_or(windows::core::Error::from(SPERR_UNINITIALIZED))?;
        let mut session = self.session.lock().unwrap();
        panic::catch_unwind(AssertUnwindSafe(|| speak(&voice, &mut session, frags, site))).unwrap_or_else(|_| {
            log("Speak panicked");
            *session = None;
            Err(E_FAIL.into())
        })
    }

    fn GetOutputFormat(
        &self,
        _target_id: *const GUID,
        _target: *const WAVEFORMATEX,
        out_id: *mut GUID,
        out: *mut *mut WAVEFORMATEX,
    ) -> Result<()> {
        if out_id.is_null() || out.is_null() {
            return Err(E_POINTER.into());
        }
        let rate = self.voice.lock().unwrap().as_ref().map(|v| v.sample_rate).ok_or(windows::core::Error::from(SPERR_UNINITIALIZED))?;
        unsafe {
            let p = CoTaskMemAlloc(size_of::<WAVEFORMATEX>()) as *mut WAVEFORMATEX;
            if p.is_null() {
                return Err(E_OUTOFMEMORY.into());
            }
            p.write_unaligned(WAVEFORMATEX {
                wFormatTag: 1,
                nChannels: 1,
                nSamplesPerSec: rate,
                nAvgBytesPerSec: rate * 2,
                nBlockAlign: 2,
                wBitsPerSample: 16,
                cbSize: 0,
            });
            *out_id = SPDFID_WAVE_FORMAT_EX;
            *out = p;
        }
        Ok(())
    }
}

enum Act {
    Go,
    Abort,
    Skip(i32),
}

struct Pending {
    at: u64,
    event: SPEVENT,
}

/// The output side of one Speak call: the site, what has been written, and
/// the settings the site can change while it runs.
struct Out<'a> {
    site: &'a ISpTTSEngineSite,
    sample_rate: u32,
    written: u64,
    rate: i32,
    volume: u16,
    interest: u64,
    pending: Vec<Pending>,
    /// Bytes of audio per character of text, from the fragments spoken so far.
    per_char: f64,
}

fn event(id: SPEVENTENUM, kind: SPEVENTLPARAMTYPE, at: u64, w: usize, l: isize) -> SPEVENT {
    SPEVENT {
        _bitfield: (id.0 & 0xffff) | (kind.0 << 16),
        ulStreamNum: 0,
        ullAudioStreamOffset: at,
        wParam: WPARAM(w),
        lParam: LPARAM(l),
    }
}

impl Out<'_> {
    fn wants(&self, id: SPEVENTENUM) -> bool {
        self.interest & (1u64 << id.0) != 0
    }

    fn actions(&mut self) -> Act {
        let a = unsafe { self.site.GetActions() } as i32;
        if a & SPVES_RATE.0 != 0
            && let Ok(r) = unsafe { self.site.GetRate() }
        {
            self.rate = r;
        }
        if a & SPVES_VOLUME.0 != 0
            && let Ok(v) = unsafe { self.site.GetVolume() }
        {
            self.volume = v;
        }
        if a & SPVES_ABORT.0 != 0 {
            return Act::Abort;
        }
        if a & SPVES_SKIP.0 != 0 {
            let (mut kind, mut n) = (SPVSKIPTYPE(0), 0i32);
            if unsafe { self.site.GetSkipInfo(&mut kind, &mut n) }.is_ok() {
                if n > 0 {
                    return Act::Skip(n);
                }
                let _ = unsafe { self.site.CompleteSkip(0) };
            }
        }
        Act::Go
    }

    /// Sends the events due before `before`, placed between the audio
    /// written so far and `cap`.
    fn flush_events(&mut self, before: u64, cap: u64) {
        let now = self.written;
        let due: Vec<SPEVENT> = {
            let (due, keep): (Vec<Pending>, Vec<Pending>) = self.pending.drain(..).partition(|p| p.at < before);
            self.pending = keep;
            due.into_iter()
                .map(|mut p| {
                    p.event.ullAudioStreamOffset = p.at.max(now).min(cap) & !1;
                    p.event
                })
                .collect()
        };
        if !due.is_empty() {
            let _ = unsafe { self.site.AddEvents(due.as_ptr(), due.len() as u32) };
        }
    }

    /// `gain` is applied here rather than sent as the request's volume, so
    /// a volume change takes effect within an utterance.
    fn write(&mut self, mut data: Vec<u8>, gain: f64) -> bool {
        if data.is_empty() {
            return true;
        }
        if gain < 1.0 {
            for s in data.as_chunks_mut::<2>().0 {
                *s = ((i16::from_le_bytes(*s) as f64 * gain).round() as i16).to_le_bytes();
            }
        }
        let end = self.written + data.len() as u64;
        self.flush_events(end, end);
        match unsafe { self.site.Write(data.as_ptr() as *const _, data.len() as u32) } {
            Ok(_) => {
                self.written += data.len() as u64;
                true
            }
            Err(_) => false,
        }
    }

    fn silence(&mut self, ms: u32) -> bool {
        let mut left = ms as u64 * self.sample_rate as u64 / 1000;
        while left > 0 {
            if !matches!(self.actions(), Act::Go) {
                return false;
            }
            let n = left.min(self.sample_rate as u64 / 10).max(1);
            if !self.write(vec![0u8; n as usize * 2], 1.0) {
                return false;
            }
            left -= n;
        }
        true
    }

    fn bookmark(&mut self, f: &SPVTEXTFRAG) {
        if !self.wants(SPEI_TTS_BOOKMARK) {
            return;
        }
        let text = frag_units(f);
        let mut name: Vec<u16> = text.to_vec();
        name.push(0);
        let s = String::from_utf16_lossy(text);
        let digits: String = s.trim_start().chars().take_while(|c| c.is_ascii_digit() || *c == '-').collect();
        let w = digits.parse::<i64>().unwrap_or(0) as isize as usize;
        let e = event(SPEI_TTS_BOOKMARK, SPET_LPARAM_IS_STRING, self.written, w, name.as_ptr() as isize);
        // SAPI copies the string
        let _ = unsafe { self.site.AddEvents(&e, 1) };
    }

    /// Word and sentence boundaries for a fragment about to be spoken, at
    /// offsets estimated from its characters; they go out as the audio
    /// reaches them, and at its end any that are left.
    fn plan_boundaries(&mut self, f: &SPVTEXTFRAG, rate: i32) {
        let words = self.wants(SPEI_WORD_BOUNDARY);
        let sentences = self.wants(SPEI_SENTENCE_BOUNDARY);
        if !words && !sentences {
            return;
        }
        let text = frag_units(f);
        let per_char = self.per_char / 3f64.powf(rate as f64 / 10.0);
        let base = self.written;
        let at = |i: usize| base + (i as f64 * per_char) as u64;
        let is_space = |u: u16| char::from_u32(u as u32).is_some_and(char::is_whitespace);
        let mut i = 0;
        let mut sentence_start = true;
        while i < text.len() {
            if is_space(text[i]) {
                i += 1;
                continue;
            }
            let start = i;
            while i < text.len() && !is_space(text[i]) {
                i += 1;
            }
            let src = f.ulTextSrcOffset as usize + start;
            if sentences && sentence_start {
                let end = (start..text.len())
                    .find(|&k| matches!(text[k], 0x2e | 0x21 | 0x3f) && (k + 1 == text.len() || is_space(text[k + 1])))
                    .map_or(text.len(), |k| k + 1);
                self.pending.push(Pending {
                    at: at(start),
                    event: event(SPEI_SENTENCE_BOUNDARY, SPET_LPARAM_IS_UNDEFINED, 0, end - start, src as isize),
                });
            }
            if words {
                self.pending.push(Pending {
                    at: at(start),
                    event: event(SPEI_WORD_BOUNDARY, SPET_LPARAM_IS_UNDEFINED, 0, i - start, src as isize),
                });
            }
            sentence_start = matches!(text[i - 1], 0x2e | 0x21 | 0x3f);
        }
    }
}

fn frag_units(f: &SPVTEXTFRAG) -> &[u16] {
    if f.pTextStart.is_null() || f.ulTextLen == 0 {
        return &[];
    }
    unsafe { std::slice::from_raw_parts(f.pTextStart.0, f.ulTextLen as usize) }
}

enum Spoken {
    Done,
    Aborted,
    Skipped(i32),
    /// No helper could be started.
    Failed,
}

fn speak(voice: &Voice, session: &mut Option<Session>, frags: *const SPVTEXTFRAG, site: &ISpTTSEngineSite) -> Result<()> {
    let mut interest = 0u64;
    if unsafe { site.GetEventInterest(&mut interest) }.is_err() {
        interest = u64::MAX;
    }
    let mut out = Out {
        site,
        sample_rate: voice.sample_rate,
        written: 0,
        rate: unsafe { site.GetRate() }.unwrap_or(0),
        volume: unsafe { site.GetVolume() }.unwrap_or(100),
        interest,
        pending: Vec::new(),
        // about 15 characters a second at rate 0
        per_char: voice.sample_rate as f64 * 2.0 / 15.0,
    };
    let mut skip = 0i32;
    let mut skipped = 0i32;
    let mut frag = frags;
    while !frag.is_null() {
        let f = unsafe { &*frag };
        frag = f.pNext;
        match out.actions() {
            Act::Abort => return Ok(()),
            Act::Skip(n) => {
                skip = n;
                skipped = 0;
            }
            Act::Go => {}
        }
        let action = f.State.eAction;
        if action == SPVA_Speak || action == SPVA_SpellOut || action == SPVA_Pronounce {
            let units = frag_units(f);
            let mut text = String::from_utf16_lossy(units);
            if text.trim().is_empty() {
                continue;
            }
            if skip > 0 {
                skip -= 1;
                skipped += 1;
                if skip == 0 {
                    let _ = unsafe { site.CompleteSkip(skipped) };
                }
                continue;
            }
            if action == SPVA_SpellOut {
                text = text.chars().filter(|c| !c.is_whitespace()).map(String::from).collect::<Vec<_>>().join(" ");
            }
            match speak_fragment(voice, session, &mut out, f, &text) {
                Spoken::Done => {}
                Spoken::Aborted => return Ok(()),
                Spoken::Failed => return Err(E_FAIL.into()),
                Spoken::Skipped(n) => {
                    skipped = 1;
                    skip = n - 1;
                    if skip == 0 {
                        let _ = unsafe { site.CompleteSkip(skipped) };
                    }
                }
            }
        } else if action == SPVA_Silence {
            if !out.silence(f.State.SilenceMSecs) {
                return Ok(());
            }
        } else if action == SPVA_Bookmark {
            out.bookmark(f);
        }
    }
    if skip > 0 {
        let _ = unsafe { site.CompleteSkip(skipped) };
    }
    Ok(())
}

/// A session with no reply still coming, started again if it has died or a
/// reply cut short by an abort does not finish soon.
fn ready<'s>(voice: &Voice, session: &'s mut Option<Session>) -> Option<&'s mut Session> {
    if let Some(s) = session.as_mut() {
        if s.busy {
            s.busy = !s.frames.drain(Instant::now() + DRAIN);
        }
        if s.busy || !s.child.running() {
            *session = None;
        }
    }
    if session.is_none() {
        *session = Session::start(voice);
    }
    session.as_mut()
}

fn speak_fragment(voice: &Voice, session: &mut Option<Session>, out: &mut Out, f: &SPVTEXTFRAG, text: &str) -> Spoken {
    let rate = (out.rate + f.State.RateAdj).clamp(-10, 10);
    let pitch = f.State.PitchAdj.MiddleAdj.clamp(-10, 10);
    let start = out.written;
    let chars = f.ulTextLen.max(1) as f64;
    out.plan_boundaries(f, rate);
    // A helper that has gone since its last reply cannot take the request:
    // one more, started now, gets it.
    let mut sent = false;
    for _ in 0..2 {
        let Some(s) = ready(voice, session) else {
            break;
        };
        if s.request(&voice.id, rate, pitch, text) {
            sent = true;
            break;
        }
        *session = None;
    }
    if !sent {
        out.pending.clear();
        return Spoken::Failed;
    }
    let result = follow(voice, session, out, f);
    let made = out.written - start;
    if made > 0 && matches!(result, Spoken::Done) {
        out.per_char = made as f64 / chars * 3f64.powf(rate as f64 / 10.0);
    }
    if matches!(result, Spoken::Done) {
        out.flush_events(u64::MAX, out.written);
    } else {
        out.pending.clear();
    }
    result
}

/// Writes the reply to the request just sent to the site, until it ends or
/// the site stops it.
fn follow(voice: &Voice, session: &mut Option<Session>, out: &mut Out, f: &SPVTEXTFRAG) -> Spoken {
    loop {
        let s = session.as_mut().expect("a session that took the request");
        let step = match s.frames.next(POLL) {
            None => out.actions(),
            Some(Frame::Format(r)) => {
                if r != voice.sample_rate {
                    log(&format!("{} speaks at {r} Hz, registered at {} Hz", voice.id, voice.sample_rate));
                }
                Act::Go
            }
            Some(Frame::Audio(pcm)) => match out.actions() {
                Act::Go => {
                    let gain = out.volume.min(100) as f64 / 100.0 * f.State.Volume.min(100) as f64 / 100.0;
                    if out.write(pcm, gain) { Act::Go } else { Act::Abort }
                }
                a => a,
            },
            Some(Frame::End) => {
                s.busy = false;
                return Spoken::Done;
            }
            Some(Frame::Error(m)) => {
                s.busy = false;
                log(&format!("{}: {m}", voice.id));
                return Spoken::Done;
            }
            Some(Frame::Closed) => {
                // an engine fault: this fragment is lost, the next gets a new helper
                *session = None;
                log(&format!("{} stopped during a reply", voice.helper));
                return Spoken::Done;
            }
        };
        match step {
            Act::Go => {}
            Act::Abort => return Spoken::Aborted,
            Act::Skip(n) => return Spoken::Skipped(n),
        }
    }
}
