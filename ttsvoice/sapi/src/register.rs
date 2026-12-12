//! DllRegisterServer and DllUnregisterServer.
//!
//! What a DLL serves comes from `ttsvoice-sapi.ini` beside it:
//!
//!     helper=..\dectalk-gui.exe
//!     voices=..\voices
//!
//! `helper` is the engine's executable, `voices` (any number) are folders
//! passed as `--voices`; relative paths are from the DLL's folder.
//! Registering runs `<helper> --ttsvoice voices`, writes a COM class for the
//! engine and one voice token per voice, and removes the engine's tokens for
//! voices that are gone. Each DLL writes its own registry view: the x64 one
//! the 64-bit view, the x86 one (in a 32-bit regsvr32) WOW6432Node.
//! Unregistering removes the tokens whose class this DLL file serves.

use std::path::Path;
use std::time::Duration;

use serde_json::Value;
use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SUCCESS, WIN32_ERROR};
use windows::Win32::Globalization::LocaleNameToLCID;
use windows::Win32::System::Registry::{
    HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ, KEY_WRITE, REG_OPTION_NON_VOLATILE, REG_SZ, RegCloseKey,
    RegCreateKeyExW, RegDeleteTreeW, RegEnumKeyExW, RegOpenKeyExW, RegQueryValueExW, RegSetValueExW,
};
use windows::core::{GUID, HRESULT, PCWSTR, PWSTR};

use crate::helper::Child;
use crate::{log, module_path, wide};

pub const TOKENS: &str = r"SOFTWARE\Microsoft\Speech\Voices\Tokens";
const CLASSES: &str = r"Software\Classes\CLSID";
/// Token keys are ttsvoice-<engine>-<voice id>.
const PREFIX: &str = "ttsvoice-";

/// The namespace of the engines' class ids: uuid v5 of "ttsvoice-sapi/<engine>".
const NAMESPACE: uuid::Uuid = uuid::Uuid::from_u128(0x5c1b_6f0e_93a4_4d2b_a8e1_7f4c_2d90_b316);

pub fn engine_clsid(engine: &str) -> GUID {
    let u = uuid::Uuid::new_v5(&NAMESPACE, format!("ttsvoice-sapi/{engine}").as_bytes());
    GUID::from_u128(u.as_u128())
}

fn guid_string(g: &GUID) -> String {
    format!("{{{g:?}}}").to_uppercase()
}

struct Key(HKEY);

impl Drop for Key {
    fn drop(&mut self) {
        unsafe {
            let _ = RegCloseKey(self.0);
        }
    }
}

fn check(e: WIN32_ERROR) -> windows::core::Result<()> {
    if e == ERROR_SUCCESS { Ok(()) } else { Err(e.to_hresult().into()) }
}

impl Key {
    fn create(root: HKEY, path: &str) -> windows::core::Result<Key> {
        let mut h = HKEY::default();
        let p = wide(path);
        check(unsafe {
            RegCreateKeyExW(root, PCWSTR(p.as_ptr()), None, None, REG_OPTION_NON_VOLATILE, KEY_READ | KEY_WRITE, None, &mut h, None)
        })?;
        Ok(Key(h))
    }

    fn open(root: HKEY, path: &str) -> Option<Key> {
        let mut h = HKEY::default();
        let p = wide(path);
        (unsafe { RegOpenKeyExW(root, PCWSTR(p.as_ptr()), None, KEY_READ | KEY_WRITE, &mut h) } == ERROR_SUCCESS)
            .then_some(Key(h))
    }

    fn set(&self, name: &str, value: &str) -> windows::core::Result<()> {
        let n = wide(name);
        let v = wide(value);
        let bytes = unsafe { std::slice::from_raw_parts(v.as_ptr() as *const u8, v.len() * 2) };
        check(unsafe { RegSetValueExW(self.0, PCWSTR(n.as_ptr()), None, REG_SZ, Some(bytes)) })
    }

    fn get(&self, name: &str) -> Option<String> {
        let n = wide(name);
        let mut buf = vec![0u16; 1024];
        let mut size = (buf.len() * 2) as u32;
        let e = unsafe {
            RegQueryValueExW(self.0, PCWSTR(n.as_ptr()), None, None, Some(buf.as_mut_ptr() as *mut u8), Some(&mut size))
        };
        if e != ERROR_SUCCESS {
            return None;
        }
        buf.truncate(size as usize / 2);
        while buf.last() == Some(&0) {
            buf.pop();
        }
        Some(String::from_utf16_lossy(&buf))
    }

    fn subkeys(&self) -> Vec<String> {
        let mut out = Vec::new();
        for i in 0.. {
            let mut buf = [0u16; 256];
            let mut len = buf.len() as u32;
            let e = unsafe { RegEnumKeyExW(self.0, i, Some(PWSTR(buf.as_mut_ptr())), &mut len, None, None, None, None) };
            if e != ERROR_SUCCESS {
                break;
            }
            out.push(String::from_utf16_lossy(&buf[..len as usize]));
        }
        out
    }

    fn delete_tree(&self, sub: &str) -> windows::core::Result<()> {
        let s = wide(sub);
        let e = unsafe { RegDeleteTreeW(self.0, PCWSTR(s.as_ptr())) };
        if e == ERROR_FILE_NOT_FOUND { Ok(()) } else { check(e) }
    }
}

struct Config {
    helper: String,
    voices: Vec<String>,
}

fn read_config(dir: &Path) -> Result<Config, String> {
    let path = dir.join("ttsvoice-sapi.ini");
    let text = std::fs::read_to_string(&path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    let resolve = |v: &str| -> String {
        let p = Path::new(v.trim());
        let full = if p.is_absolute() { p.to_path_buf() } else { dir.join(p) };
        std::path::absolute(&full).unwrap_or(full).to_string_lossy().into_owned()
    };
    let mut helper = None;
    let mut voices = Vec::new();
    for line in text.lines() {
        let line = line.trim().trim_start_matches('\u{feff}');
        if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        match line.split_once('=') {
            Some((k, v)) if k.trim() == "helper" => helper = Some(resolve(v)),
            Some((k, v)) if k.trim() == "voices" => voices.push(resolve(v)),
            _ => return Err(format!("{}: cannot read the line {line:?}", path.display())),
        }
    }
    let helper = helper.ok_or_else(|| format!("{} names no helper", path.display()))?;
    Ok(Config { helper, voices })
}

fn voices_args(voices: &[String]) -> Vec<String> {
    voices.iter().flat_map(|d| ["--voices".to_string(), d.clone()]).collect()
}

fn list_voices(cfg: &Config) -> Result<Value, String> {
    let mut args = vec!["--ttsvoice".to_string(), "voices".to_string()];
    args.extend(voices_args(&cfg.voices));
    let mut child = Child::spawn(&cfg.helper, &args).map_err(|e| format!("cannot start {}: {e}", cfg.helper))?;
    child.close_stdin();
    let out = child
        .read_to_end(Duration::from_secs(120))
        .ok_or_else(|| format!("{} --ttsvoice voices did not finish", cfg.helper))?;
    serde_json::from_slice(&out).map_err(|e| format!("{} --ttsvoice voices: {e}", cfg.helper))
}

fn lcid(lang: &str) -> u32 {
    const LOCALE_ALLOW_NEUTRAL_NAMES: u32 = 0x0800_0000;
    let w = wide(lang);
    match unsafe { LocaleNameToLCID(PCWSTR(w.as_ptr()), LOCALE_ALLOW_NEUTRAL_NAMES) } {
        0 => 0x1000,
        n => n,
    }
}

fn title(s: &str) -> String {
    let mut c = s.chars();
    c.next().map(|f| f.to_uppercase().chain(c).collect()).unwrap_or_default()
}

fn str_field<'a>(v: &'a Value, k: &str) -> &'a str {
    v.get(k).and_then(Value::as_str).unwrap_or("")
}

pub fn register(root: HKEY) -> Result<usize, String> {
    let dll = module_path().ok_or("cannot find this DLL's path")?;
    let dir = dll.parent().ok_or("this DLL has no folder")?;
    let cfg = read_config(dir)?;
    let doc = list_voices(&cfg)?;
    let engine = str_field(&doc, "engine");
    if engine.is_empty() || !engine.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-') {
        return Err(format!("{}: bad engine name {engine:?}", cfg.helper));
    }
    let product = str_field(&doc, "product");
    let vendor = str_field(&doc, "vendor");
    let clsid = guid_string(&engine_clsid(engine));
    let dll = dll.to_string_lossy().into_owned();
    let e = |e: windows::core::Error| e.message();

    let class = Key::create(root, &format!(r"{CLASSES}\{clsid}")).map_err(e)?;
    class.set("", &format!("{product} (ttsvoice SAPI 5 engine)")).map_err(e)?;
    let server = Key::create(class.0, "InprocServer32").map_err(e)?;
    server.set("", &dll).map_err(e)?;
    server.set("ThreadingModel", "Both").map_err(e)?;

    let tokens = Key::create(root, TOKENS).map_err(e)?;
    let mine = format!("{PREFIX}{engine}-");
    for name in tokens.subkeys() {
        if name.starts_with(&mine) {
            tokens.delete_tree(&name).map_err(e)?;
        }
    }
    let voices = doc.get("voices").and_then(Value::as_array).cloned().unwrap_or_default();
    for v in &voices {
        let id = str_field(v, "id");
        let name = str_field(v, "name");
        // a name is unique within its engine only: "Paul" is more than one engine's
        let display = if name.starts_with(product) { name.to_string() } else { format!("{product} {name}") };
        let lang = format!("{:x}", lcid(str_field(v, "lang")));
        let t = Key::create(tokens.0, &format!("{mine}{id}")).map_err(e)?;
        t.set("", &display).map_err(e)?;
        t.set(&lang, &display).map_err(e)?;
        t.set("CLSID", &clsid).map_err(e)?;
        t.set("TtsvoiceHelper", &cfg.helper).map_err(e)?;
        t.set("TtsvoiceVoice", id).map_err(e)?;
        // a string: Wine's ISpDataKey::GetDWORD is a stub
        let rate = v.get("sample_rate").and_then(Value::as_u64).unwrap_or(0);
        t.set("TtsvoiceSampleRate", &rate.to_string()).map_err(e)?;
        for (i, d) in cfg.voices.iter().enumerate() {
            t.set(&format!("TtsvoiceVoices{i}"), d).map_err(e)?;
        }
        let a = Key::create(t.0, "Attributes").map_err(e)?;
        a.set("Name", &display).map_err(e)?;
        a.set("Gender", &title(str_field(v, "gender"))).map_err(e)?;
        a.set("Age", &title(str_field(v, "age"))).map_err(e)?;
        a.set("Language", &lang).map_err(e)?;
        a.set("Vendor", vendor).map_err(e)?;
    }
    log(&format!("registered {} {engine} voices, {clsid}, helper {}", voices.len(), cfg.helper));
    Ok(voices.len())
}

/// Removes every ttsvoice token whose class is served by this DLL file, and
/// those classes.
pub fn unregister(root: HKEY) -> Result<usize, String> {
    let dll = module_path().ok_or("cannot find this DLL's path")?;
    let dll = dll.to_string_lossy().to_lowercase();
    let Some(tokens) = Key::open(root, TOKENS) else {
        return Ok(0);
    };
    let mut classes: Vec<String> = Vec::new();
    let mut n = 0;
    for name in tokens.subkeys() {
        if !name.starts_with(PREFIX) {
            continue;
        }
        let Some(clsid) = Key::open(tokens.0, &name).and_then(|t| t.get("CLSID")) else {
            continue;
        };
        let served = Key::open(root, &format!(r"{CLASSES}\{clsid}\InprocServer32")).and_then(|k| k.get(""));
        if served.is_some_and(|p| p.to_lowercase() == dll) {
            tokens.delete_tree(&name).map_err(|e| e.message())?;
            n += 1;
            if !classes.contains(&clsid) {
                classes.push(clsid);
            }
        }
    }
    if let Some(c) = Key::open(root, CLASSES) {
        for clsid in &classes {
            c.delete_tree(clsid).map_err(|e| e.message())?;
        }
    }
    log(&format!("unregistered {n} voices"));
    Ok(n)
}

pub fn root(user: bool) -> HKEY {
    if user { HKEY_CURRENT_USER } else { HKEY_LOCAL_MACHINE }
}

pub fn to_hresult(r: Result<usize, String>) -> HRESULT {
    match r {
        Ok(_) => HRESULT(0),
        Err(m) => {
            log(&m);
            // SELFREG_E_CLASS
            HRESULT(0x8004_0201u32 as i32)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clsids_differ_per_engine_and_stay_put() {
        assert_ne!(engine_clsid("dectalk"), engine_clsid("loqdave"));
        assert_eq!(engine_clsid("dectalk"), engine_clsid("dectalk"));
        assert_eq!(guid_string(&GUID::from_u128(0x0123_4567_89ab_cdef_0123_4567_89ab_cdef)), "{01234567-89AB-CDEF-0123-456789ABCDEF}");
    }

    #[test]
    fn titles() {
        assert_eq!(title("male"), "Male");
        assert_eq!(title("senior"), "Senior");
    }
}
