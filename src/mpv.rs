//! Минимальная обёртка над libmpv, загружаемой динамически (libmpv-2.dll).
//!
//! Динамическая загрузка вместо линковки: для сборки не нужны .lib/.a файлы
//! и pkg-config, достаточно `cargo build`, а DLL просто лежит рядом с exe.

use libloading::{Library, Symbol};
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;
use std::ptr;

#[repr(C)]
pub struct RawHandle {
    _private: [u8; 0],
}

#[repr(C)]
pub struct RawEvent {
    pub event_id: c_int,
    pub error: c_int,
    pub reply_userdata: u64,
    pub data: *mut c_void,
}

#[repr(C)]
struct RawClientMessage {
    num_args: c_int,
    args: *const *const c_char,
}

// Номера событий из mpv/client.h (стабильная часть API).
pub const EVENT_NONE: c_int = 0;
pub const EVENT_SHUTDOWN: c_int = 1;
pub const EVENT_CLIENT_MESSAGE: c_int = 16;

type FnCreate = unsafe extern "C" fn() -> *mut RawHandle;
type FnInitialize = unsafe extern "C" fn(*mut RawHandle) -> c_int;
type FnTerminateDestroy = unsafe extern "C" fn(*mut RawHandle);
type FnSetOptionString = unsafe extern "C" fn(*mut RawHandle, *const c_char, *const c_char) -> c_int;
type FnCommand = unsafe extern "C" fn(*mut RawHandle, *mut *const c_char) -> c_int;
type FnWaitEvent = unsafe extern "C" fn(*mut RawHandle, f64) -> *mut RawEvent;
type FnErrorString = unsafe extern "C" fn(c_int) -> *const c_char;
type FnGetPropertyString = unsafe extern "C" fn(*mut RawHandle, *const c_char) -> *mut c_char;
type FnFree = unsafe extern "C" fn(*mut c_void);
pub type FnWakeup = unsafe extern "C" fn(*mut RawHandle);

#[cfg_attr(not(windows), allow(dead_code))]
struct Api {
    create: FnCreate,
    initialize: FnInitialize,
    terminate_destroy: FnTerminateDestroy,
    set_option_string: FnSetOptionString,
    command: FnCommand,
    wait_event: FnWaitEvent,
    error_string: FnErrorString,
    get_property_string: FnGetPropertyString,
    free: FnFree,
    wakeup: FnWakeup,
}

pub enum Event {
    Shutdown,
    ClientMessage(Vec<String>),
    Other,
}

pub struct Mpv {
    handle: *mut RawHandle,
    api: Api,
    // Библиотека должна жить дольше указателей на её функции.
    _lib: Library,
}

/// Имена DLL, под которыми libmpv встречается в популярных сборках.
const DLL_NAMES: &[&str] = &["libmpv-2.dll", "mpv-2.dll", "libmpv.so.2", "libmpv.so"];

impl Mpv {
    pub fn load(dir: &Path) -> Result<Self, String> {
        let mut last_err = String::new();
        let lib = DLL_NAMES
            .iter()
            .find_map(|name| {
                // Сначала рядом с exe, потом по стандартным путям поиска.
                let local = dir.join(name);
                let attempt = unsafe { Library::new(&local).or_else(|_| Library::new(*name)) };
                attempt.map_err(|e| last_err = e.to_string()).ok()
            })
            .ok_or_else(|| format!("Не найдена libmpv-2.dll рядом с программой.\n\n{last_err}"))?;

        unsafe {
            let api = Api {
                create: *sym(&lib, b"mpv_create\0")?,
                initialize: *sym(&lib, b"mpv_initialize\0")?,
                terminate_destroy: *sym(&lib, b"mpv_terminate_destroy\0")?,
                set_option_string: *sym(&lib, b"mpv_set_option_string\0")?,
                command: *sym(&lib, b"mpv_command\0")?,
                wait_event: *sym(&lib, b"mpv_wait_event\0")?,
                error_string: *sym(&lib, b"mpv_error_string\0")?,
                get_property_string: *sym(&lib, b"mpv_get_property_string\0")?,
                free: *sym(&lib, b"mpv_free\0")?,
                wakeup: *sym(&lib, b"mpv_wakeup\0")?,
            };
            let handle = (api.create)();
            if handle.is_null() {
                return Err("mpv_create вернул NULL".into());
            }
            Ok(Mpv { handle, api, _lib: lib })
        }
    }

    fn check(&self, code: c_int, what: &str) -> Result<(), String> {
        if code >= 0 {
            return Ok(());
        }
        let msg = unsafe { CStr::from_ptr((self.api.error_string)(code)) };
        Err(format!("{what}: {}", msg.to_string_lossy()))
    }

    pub fn set_option(&self, name: &str, value: &str) -> Result<(), String> {
        let n = cstr(name);
        let v = cstr(value);
        let code = unsafe { (self.api.set_option_string)(self.handle, n.as_ptr(), v.as_ptr()) };
        self.check(code, &format!("опция {name}={value}"))
    }

    pub fn initialize(&self) -> Result<(), String> {
        let code = unsafe { (self.api.initialize)(self.handle) };
        self.check(code, "mpv_initialize")
    }

    pub fn command(&self, args: &[&str]) -> Result<(), String> {
        let owned: Vec<CString> = args.iter().map(|a| cstr(a)).collect();
        let mut ptrs: Vec<*const c_char> = owned.iter().map(|c| c.as_ptr()).collect();
        ptrs.push(ptr::null());
        let code = unsafe { (self.api.command)(self.handle, ptrs.as_mut_ptr()) };
        self.check(code, &format!("команда {}", args.first().unwrap_or(&"")))
    }

    #[cfg_attr(not(windows), allow(dead_code))]
    pub fn get_property(&self, name: &str) -> Option<String> {
        let n = cstr(name);
        unsafe {
            let p = (self.api.get_property_string)(self.handle, n.as_ptr());
            if p.is_null() {
                return None;
            }
            let v = CStr::from_ptr(p).to_string_lossy().into_owned();
            (self.api.free)(p as *mut c_void);
            Some(v)
        }
    }

    /// Функция mpv_wakeup и хэндл для неё: прерывает wait_event из другого потока
    /// (mpv_wakeup потокобезопасна и ничего не ждёт).
    #[cfg_attr(not(windows), allow(dead_code))]
    pub fn waker(&self) -> (FnWakeup, usize) {
        (self.api.wakeup, self.handle as usize)
    }

    /// Блокируется до следующего события (timeout < 0 — ждать бесконечно).
    pub fn wait_event(&self, timeout: f64) -> Event {
        unsafe {
            let ev = &*(self.api.wait_event)(self.handle, timeout);
            match ev.event_id {
                EVENT_SHUTDOWN => Event::Shutdown,
                EVENT_CLIENT_MESSAGE if !ev.data.is_null() => {
                    let msg = &*(ev.data as *const RawClientMessage);
                    let args = (0..msg.num_args.max(0) as usize)
                        .map(|i| CStr::from_ptr(*msg.args.add(i)).to_string_lossy().into_owned())
                        .collect();
                    Event::ClientMessage(args)
                }
                EVENT_NONE => Event::Other,
                _ => Event::Other,
            }
        }
    }
}

impl Drop for Mpv {
    fn drop(&mut self) {
        unsafe { (self.api.terminate_destroy)(self.handle) };
    }
}

unsafe fn sym<'a, T>(lib: &'a Library, name: &[u8]) -> Result<Symbol<'a, T>, String> {
    lib.get(name).map_err(|e| {
        let n = String::from_utf8_lossy(&name[..name.len() - 1]);
        format!("В libmpv нет функции {n}: {e}")
    })
}

/// Пути и имена файлов в Windows не содержат NUL, но на всякий случай не паникуем.
fn cstr(s: &str) -> CString {
    CString::new(s.replace('\0', "")).expect("NUL уже удалён")
}
