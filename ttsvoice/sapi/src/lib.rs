//! ttsvoice's SAPI 5 front end: one TTS engine DLL for every ttsbuild engine.
//!
//! The DLL links no engine. A voice token names the engine's executable (its
//! "helper"), the voice id and any `--voices` folders; the engine object runs
//! `<helper> --ttsvoice serve` and speaks each text fragment through it
//! (ttsvoice/PROTOCOL.md). Registration (register.rs) reads the helper from
//! `ttsvoice-sapi.ini` beside the DLL and the voices from the helper itself.
//!
//!     regsvr32 /s ttsvoice-sapi-x64.dll            per machine (admin)
//!     regsvr32 /s /u ttsvoice-sapi-x64.dll
//!     regsvr32 /s /n /i:user ttsvoice-sapi-x64.dll per user, HKCU (no admin)
//!     regsvr32 /s /u /n /i:user ttsvoice-sapi-x64.dll
//!
//! SAPI lists voices from HKLM only (and token enumerators), so a per-user
//! registration is seen only by programs that read the HKCU Voices category.
//!
//! Set TTSVOICE_SAPI_LOG to a file path to have the DLL log what goes wrong.

use std::ffi::c_void;
use std::io::Write;
use std::panic::{self, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::{AtomicIsize, Ordering};

use windows::Win32::Foundation::{CLASS_E_NOAGGREGATION, E_FAIL, E_POINTER, E_UNEXPECTED, HMODULE, S_FALSE, S_OK};
use windows::Win32::System::Com::{IClassFactory, IClassFactory_Impl};
use windows::Win32::System::LibraryLoader::{
    GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS, GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, GetModuleFileNameW,
    GetModuleHandleExW,
};
use windows::core::{BOOL, GUID, HRESULT, IUnknown, Interface, PCWSTR, Ref, Result, implement};

mod engine;
mod helper;
mod register;

pub(crate) static OBJECTS: AtomicIsize = AtomicIsize::new(0);
static LOCKS: AtomicIsize = AtomicIsize::new(0);

pub(crate) fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

pub(crate) fn module_path() -> Option<PathBuf> {
    let mut h = HMODULE::default();
    unsafe {
        GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            PCWSTR(module_path as *const u16),
            &mut h,
        )
        .ok()?;
        let mut buf = vec![0u16; 32768];
        let n = GetModuleFileNameW(Some(h), &mut buf) as usize;
        (n > 0 && n < buf.len()).then(|| PathBuf::from(String::from_utf16_lossy(&buf[..n])))
    }
}

pub(crate) fn log(msg: &str) {
    let Some(path) = std::env::var_os("TTSVOICE_SAPI_LOG") else {
        return;
    };
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = writeln!(f, "[{} {}-bit] {msg}", std::process::id(), usize::BITS);
    }
}

#[implement(IClassFactory)]
struct Factory;

impl IClassFactory_Impl for Factory_Impl {
    fn CreateInstance(&self, outer: Ref<IUnknown>, riid: *const GUID, ppv: *mut *mut c_void) -> Result<()> {
        if ppv.is_null() {
            return Err(E_POINTER.into());
        }
        unsafe { *ppv = std::ptr::null_mut() };
        if outer.is_some() {
            return Err(CLASS_E_NOAGGREGATION.into());
        }
        let unk: IUnknown = engine::Engine::new().into();
        unsafe { unk.query(riid, ppv) }.ok()
    }

    fn LockServer(&self, lock: BOOL) -> Result<()> {
        if lock.as_bool() {
            LOCKS.fetch_add(1, Ordering::SeqCst);
        } else {
            LOCKS.fetch_sub(1, Ordering::SeqCst);
        }
        Ok(())
    }
}

/// Serves whatever class it is asked for: only a CLSID registered with this
/// file as its server reaches it, and each engine's is its own (register.rs).
///
/// # Safety
/// COM's contract: `riid` points to an IID and `ppv` to writable storage.
#[unsafe(no_mangle)]
pub unsafe extern "system" fn DllGetClassObject(_clsid: *const GUID, riid: *const GUID, ppv: *mut *mut c_void) -> HRESULT {
    if ppv.is_null() {
        return E_POINTER;
    }
    unsafe { *ppv = std::ptr::null_mut() };
    let f: IClassFactory = Factory.into();
    unsafe { f.query(riid, ppv) }
}

#[unsafe(no_mangle)]
pub extern "system" fn DllCanUnloadNow() -> HRESULT {
    if OBJECTS.load(Ordering::SeqCst) == 0 && LOCKS.load(Ordering::SeqCst) == 0 { S_OK } else { S_FALSE }
}

fn guarded(f: impl FnOnce() -> HRESULT) -> HRESULT {
    panic::catch_unwind(AssertUnwindSafe(f)).unwrap_or(E_UNEXPECTED)
}

#[unsafe(no_mangle)]
pub extern "system" fn DllRegisterServer() -> HRESULT {
    guarded(|| register::to_hresult(register::register(register::root(false))))
}

#[unsafe(no_mangle)]
pub extern "system" fn DllUnregisterServer() -> HRESULT {
    guarded(|| register::to_hresult(register::unregister(register::root(false))))
}

/// `regsvr32 /n /i:user` (or `/i:machine`): the same as DllRegisterServer,
/// in HKCU for "user".
///
/// # Safety
/// `cmdline` is null or a NUL-terminated UTF-16 string, as regsvr32 passes it.
#[unsafe(no_mangle)]
pub unsafe extern "system" fn DllInstall(install: BOOL, cmdline: PCWSTR) -> HRESULT {
    guarded(|| {
        let arg = if cmdline.is_null() { String::new() } else { unsafe { cmdline.to_string() }.unwrap_or_default() };
        let user = match arg.trim().to_ascii_lowercase().as_str() {
            "user" => true,
            "" | "machine" => false,
            _ => return E_FAIL,
        };
        let root = register::root(user);
        if install.as_bool() {
            register::to_hresult(register::register(root))
        } else {
            register::to_hresult(register::unregister(root))
        }
    })
}
