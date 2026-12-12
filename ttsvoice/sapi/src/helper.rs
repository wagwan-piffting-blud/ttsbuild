//! The engine's helper, `<exe> --ttsvoice ...`: a child with no window, its
//! stdin and stdout pipes, its stderr thrown away. Only its own three
//! handles are inherited, so a helper started by another engine object at the
//! same moment cannot hold this one's pipes open.

use std::ffi::c_void;
use std::path::Path;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{
    CloseHandle, GENERIC_WRITE, HANDLE, HANDLE_FLAG_INHERIT, HANDLE_FLAGS, SetHandleInformation, WAIT_TIMEOUT,
};
use windows::Win32::Security::SECURITY_ATTRIBUTES;
use windows::Win32::Storage::FileSystem::{
    CreateFileW, FILE_ATTRIBUTE_NORMAL, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING, ReadFile, WriteFile,
};
use windows::Win32::System::Pipes::CreatePipe;
use windows::Win32::System::Threading::{
    CREATE_NO_WINDOW, CreateProcessW, DeleteProcThreadAttributeList, EXTENDED_STARTUPINFO_PRESENT,
    InitializeProcThreadAttributeList, LPPROC_THREAD_ATTRIBUTE_LIST, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
    PROCESS_INFORMATION, STARTF_USESTDHANDLES, STARTUPINFOEXW, STARTUPINFOW, TerminateProcess,
    UpdateProcThreadAttribute, WaitForSingleObject,
};
use windows::core::{PCWSTR, PWSTR};

use crate::wide;

#[derive(Clone, Copy)]
struct Handle(HANDLE);
// Kernel handles may be used from any thread.
unsafe impl Send for Handle {}

pub struct Child {
    process: Handle,
    stdin: Option<Handle>,
    stdout: Option<Handle>,
}

/// One argument as the MSVC runtime splits a command line.
fn quote(arg: &str, out: &mut String) {
    if !arg.is_empty() && !arg.contains([' ', '\t', '\n', '\x0b', '"']) {
        out.push_str(arg);
        return;
    }
    out.push('"');
    let mut slashes = 0;
    for c in arg.chars() {
        if c == '\\' {
            slashes += 1;
            continue;
        }
        let n = if c == '"' { slashes * 2 + 1 } else { slashes };
        out.extend(std::iter::repeat_n('\\', n));
        out.push(c);
        slashes = 0;
    }
    out.extend(std::iter::repeat_n('\\', slashes * 2));
    out.push('"');
}

fn close(h: HANDLE) {
    unsafe {
        let _ = CloseHandle(h);
    }
}

impl Child {
    pub fn spawn(exe: &str, args: &[String]) -> windows::core::Result<Child> {
        let mut line = String::new();
        quote(exe, &mut line);
        for a in args {
            line.push(' ');
            quote(a, &mut line);
        }
        let mut line = wide(&line);
        let dir = Path::new(exe).parent().map(|d| wide(&d.to_string_lossy()));
        let sa = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: std::ptr::null_mut(),
            bInheritHandle: true.into(),
        };
        unsafe {
            let (mut in_r, mut in_w, mut out_r, mut out_w) = (HANDLE::default(), HANDLE::default(), HANDLE::default(), HANDLE::default());
            CreatePipe(&mut in_r, &mut in_w, Some(&sa), 1 << 16)?;
            if let Err(e) = CreatePipe(&mut out_r, &mut out_w, Some(&sa), 1 << 16) {
                close(in_r);
                close(in_w);
                return Err(e);
            }
            let _ = SetHandleInformation(in_w, HANDLE_FLAG_INHERIT.0, HANDLE_FLAGS(0));
            let _ = SetHandleInformation(out_r, HANDLE_FLAG_INHERIT.0, HANDLE_FLAGS(0));
            let nul = CreateFileW(
                windows::core::w!("NUL"),
                GENERIC_WRITE.0,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                Some(&sa),
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL,
                None,
            )
            .unwrap_or_default();

            let inherit = [in_r, out_w, nul];
            let mut size = 0usize;
            let _ = InitializeProcThreadAttributeList(None, 1, None, &mut size);
            let mut attrs = vec![0u8; size.max(64)];
            let list = LPPROC_THREAD_ATTRIBUTE_LIST(attrs.as_mut_ptr() as *mut c_void);
            let listed = InitializeProcThreadAttributeList(Some(list), 1, None, &mut size).is_ok()
                && UpdateProcThreadAttribute(
                    list,
                    0,
                    PROC_THREAD_ATTRIBUTE_HANDLE_LIST as usize,
                    Some(inherit.as_ptr() as *const c_void),
                    size_of_val(&inherit),
                    None,
                    None,
                )
                .is_ok();

            let si = STARTUPINFOEXW {
                StartupInfo: STARTUPINFOW {
                    cb: if listed { size_of::<STARTUPINFOEXW>() } else { size_of::<STARTUPINFOW>() } as u32,
                    dwFlags: STARTF_USESTDHANDLES,
                    hStdInput: in_r,
                    hStdOutput: out_w,
                    hStdError: nul,
                    ..Default::default()
                },
                lpAttributeList: if listed { list } else { LPPROC_THREAD_ATTRIBUTE_LIST::default() },
            };
            let mut flags = CREATE_NO_WINDOW;
            if listed {
                flags |= EXTENDED_STARTUPINFO_PRESENT;
            }
            let mut pi = PROCESS_INFORMATION::default();
            let made = CreateProcessW(
                None,
                Some(PWSTR(line.as_mut_ptr())),
                None,
                None,
                true,
                flags,
                None,
                dir.as_ref().map_or(PCWSTR::null(), |d| PCWSTR(d.as_ptr())),
                &si.StartupInfo,
                &mut pi,
            );
            if listed {
                DeleteProcThreadAttributeList(list);
            }
            close(in_r);
            close(out_w);
            if !nul.is_invalid() {
                close(nul);
            }
            if let Err(e) = made {
                close(in_w);
                close(out_r);
                return Err(e);
            }
            close(pi.hThread);
            Ok(Child { process: Handle(pi.hProcess), stdin: Some(Handle(in_w)), stdout: Some(Handle(out_r)) })
        }
    }

    pub fn write_all(&mut self, mut data: &[u8]) -> bool {
        let Some(h) = self.stdin else {
            return false;
        };
        while !data.is_empty() {
            let mut n = 0u32;
            if unsafe { WriteFile(h.0, Some(data), Some(&mut n), None) }.is_err() || n == 0 {
                return false;
            }
            data = &data[n as usize..];
        }
        true
    }

    pub fn close_stdin(&mut self) {
        if let Some(h) = self.stdin.take() {
            close(h.0);
        }
    }

    pub fn running(&self) -> bool {
        unsafe { WaitForSingleObject(self.process.0, 0) == WAIT_TIMEOUT }
    }

    pub fn wait(&self, ms: u32) -> bool {
        unsafe { WaitForSingleObject(self.process.0, ms) != WAIT_TIMEOUT }
    }

    pub fn kill(&self) {
        unsafe {
            let _ = TerminateProcess(self.process.0, 1);
        }
    }

    /// Hands stdout to a thread that cuts it into reply frames.
    pub fn frames(&mut self) -> Option<Frames> {
        let out = self.stdout.take()?;
        let (tx, rx) = mpsc::channel();
        let thread = std::thread::Builder::new()
            .name("ttsvoice-sapi-reader".into())
            .spawn(move || {
                let out = out;
                loop {
                    let mut head = [0u8; 5];
                    if !read_exact(out.0, &mut head) {
                        break;
                    }
                    let n = u32::from_le_bytes([head[1], head[2], head[3], head[4]]) as usize;
                    let mut body = vec![0u8; n];
                    if !read_exact(out.0, &mut body) {
                        break;
                    }
                    let f = match head[0] {
                        b'F' if n == 4 => Frame::Format(u32::from_le_bytes([body[0], body[1], body[2], body[3]])),
                        b'A' => Frame::Audio(body),
                        b'E' => Frame::End,
                        b'X' => Frame::Error(String::from_utf8_lossy(&body).into_owned()),
                        _ => break,
                    };
                    if tx.send(f).is_err() {
                        break;
                    }
                }
                close(out.0);
                let _ = tx.send(Frame::Closed);
            })
            .ok()?;
        Some(Frames { rx, thread: Some(thread) })
    }

    /// Everything the helper writes, once it has exited; None if it is not
    /// done by the deadline.
    pub fn read_to_end(&mut self, limit: Duration) -> Option<Vec<u8>> {
        let out = self.stdout.take()?;
        let (tx, rx) = mpsc::channel();
        let thread = std::thread::spawn(move || {
            let out = out;
            let mut all = Vec::new();
            let mut buf = [0u8; 8192];
            loop {
                let mut n = 0u32;
                if unsafe { ReadFile(out.0, Some(&mut buf), Some(&mut n), None) }.is_err() || n == 0 {
                    break;
                }
                all.extend_from_slice(&buf[..n as usize]);
            }
            close(out.0);
            let _ = tx.send(all);
        });
        match rx.recv_timeout(limit) {
            Ok(all) => {
                let _ = thread.join();
                Some(all)
            }
            Err(_) => {
                self.kill();
                let _ = rx.recv_timeout(Duration::from_secs(5));
                None
            }
        }
    }
}

impl Drop for Child {
    fn drop(&mut self) {
        self.close_stdin();
        if self.running() && !self.wait(300) {
            self.kill();
            self.wait(1000);
        }
        if let Some(h) = self.stdout.take() {
            close(h.0);
        }
        close(self.process.0);
    }
}

fn read_exact(h: HANDLE, mut buf: &mut [u8]) -> bool {
    while !buf.is_empty() {
        let mut n = 0u32;
        if unsafe { ReadFile(h, Some(buf), Some(&mut n), None) }.is_err() || n == 0 {
            return false;
        }
        buf = &mut buf[n as usize..];
    }
    true
}

pub enum Frame {
    Format(u32),
    Audio(Vec<u8>),
    End,
    Error(String),
    /// The helper's stdout closed: it exited, or wrote something that is not a frame.
    Closed,
}

pub struct Frames {
    rx: Receiver<Frame>,
    thread: Option<JoinHandle<()>>,
}

impl Frames {
    /// None when nothing came within `wait`.
    pub fn next(&self, wait: Duration) -> Option<Frame> {
        match self.rx.recv_timeout(wait) {
            Ok(f) => Some(f),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => Some(Frame::Closed),
        }
    }

    /// Reads to the end of the reply under way: true at E or X, false if
    /// the deadline passed or the helper went away first.
    pub fn drain(&self, deadline: Instant) -> bool {
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            match self.next(left) {
                Some(Frame::End | Frame::Error(_)) => return true,
                Some(Frame::Closed) | None => return false,
                Some(_) => {}
            }
        }
    }
}

impl Drop for Frames {
    fn drop(&mut self) {
        // The child is gone by now (Child is dropped first), so the read ends.
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::quote;

    fn q(s: &str) -> String {
        let mut o = String::new();
        quote(s, &mut o);
        o
    }

    #[test]
    fn quoting() {
        assert_eq!(q("serve"), "serve");
        assert_eq!(q(r"C:\Program Files\DECTalk\dectalk-gui.exe"), r#""C:\Program Files\DECTalk\dectalk-gui.exe""#);
        assert_eq!(q(r"D:\voices dir\"), r#""D:\voices dir\\""#);
        assert_eq!(q(r#"a"b"#), r#""a\"b""#);
        assert_eq!(q(""), r#""""#);
    }
}
