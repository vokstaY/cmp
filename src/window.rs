//! Окно mpv: родитель для диалогов (raw-window-handle) и иконка CMP.
#![cfg(windows)]

use raw_window_handle::{
    DisplayHandle, HandleError, HasDisplayHandle, HasWindowHandle, RawDisplayHandle, RawWindowHandle,
    WindowHandle, Win32WindowHandle, WindowsDisplayHandle,
};
use std::ffi::c_void;
use std::num::NonZeroIsize;
use std::sync::atomic::{AtomicBool, AtomicIsize, AtomicUsize, Ordering};

use crate::mpv::FnWakeup;

pub struct Parent(pub isize);

impl HasWindowHandle for Parent {
    fn window_handle(&self) -> Result<WindowHandle<'_>, HandleError> {
        let hwnd = NonZeroIsize::new(self.0).ok_or(HandleError::Unavailable)?;
        let raw = RawWindowHandle::Win32(Win32WindowHandle::new(hwnd));
        // SAFETY: окно mpv живёт всё время, пока открыт модальный диалог.
        Ok(unsafe { WindowHandle::borrow_raw(raw) })
    }
}

impl HasDisplayHandle for Parent {
    fn display_handle(&self) -> Result<DisplayHandle<'_>, HandleError> {
        let raw = RawDisplayHandle::Windows(WindowsDisplayHandle::new());
        Ok(unsafe { DisplayHandle::borrow_raw(raw) })
    }
}

#[link(name = "user32")]
extern "system" {
    fn LoadImageW(inst: *mut c_void, name: *const u16, kind: u32, cx: i32, cy: i32, flags: u32) -> *mut c_void;
    fn SendMessageW(hwnd: *mut c_void, msg: u32, wparam: usize, lparam: isize) -> isize;
    fn GetSystemMetrics(index: i32) -> i32;
    fn SetWindowLongPtrW(hwnd: *mut c_void, index: i32, value: isize) -> isize;
    fn GetWindowLongPtrW(hwnd: *mut c_void, index: i32) -> isize;
    fn CallWindowProcW(prev: isize, hwnd: *mut c_void, msg: u32, wparam: usize, lparam: isize) -> isize;
    fn GetDpiForWindow(hwnd: *mut c_void) -> u32;
}
#[link(name = "kernel32")]
extern "system" {
    fn GetModuleHandleW(name: *const u16) -> *mut c_void;
}

const IMAGE_ICON: u32 = 1;
const WM_SETICON: u32 = 0x0080;
const ICON_SMALL: usize = 0;
const ICON_BIG: usize = 1;
const SM_CXICON: i32 = 11;
const SM_CYICON: i32 = 12;
const SM_CXSMICON: i32 = 49;
const SM_CYSMICON: i32 = 50;

/// Ставит окну иконку IDI_ICON1 из CMP.exe (маленькую — для заголовка, большую — для
/// панели задач и Alt+Tab).
pub fn set_icon(hwnd: isize) {
    let name: Vec<u16> = "IDI_ICON1".encode_utf16().chain(std::iter::once(0)).collect();
    unsafe {
        let inst = GetModuleHandleW(std::ptr::null());
        for (which, cx, cy) in [
            (ICON_SMALL, GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON)),
            (ICON_BIG, GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON)),
        ] {
            let icon = LoadImageW(inst, name.as_ptr(), IMAGE_ICON, cx, cy, 0);
            if !icon.is_null() {
                SendMessageW(hwnd as *mut c_void, WM_SETICON, which, icon as isize);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Минимальный размер окна и «окно сейчас тянут за край».
//
// Оконная процедура mpv подменяется своей (окно в том же процессе, это разрешено),
// она работает в потоке окна mpv. Отсюда нельзя звать mpv_command — только выставить
// флаг и разбудить основной цикл через mpv_wakeup.
// ---------------------------------------------------------------------------

/// Минимальный размер окна в логических пикселях (при 150% — 900x720 физических).
const MIN_W: i32 = 600;
const MIN_H: i32 = 480;

const GWLP_WNDPROC: i32 = -4;
const WM_GETMINMAXINFO: u32 = 0x0024;
const WM_SIZING: u32 = 0x0214;
const WM_EXITSIZEMOVE: u32 = 0x0232;

static OLD_PROC: AtomicIsize = AtomicIsize::new(0);
static WAKE_FN: AtomicUsize = AtomicUsize::new(0);
static WAKE_CTX: AtomicUsize = AtomicUsize::new(0);
static SIZING: AtomicBool = AtomicBool::new(false);
static SIZING_CHANGED: AtomicBool = AtomicBool::new(false);

#[repr(C)]
struct Point {
    x: i32,
    y: i32,
}

#[repr(C)]
struct MinMaxInfo {
    reserved: Point,
    max_size: Point,
    max_position: Point,
    min_track: Point,
    max_track: Point,
}

fn wake() {
    let f = WAKE_FN.load(Ordering::Acquire);
    let ctx = WAKE_CTX.load(Ordering::Acquire);
    if f != 0 && ctx != 0 {
        unsafe {
            let f: FnWakeup = std::mem::transmute(f);
            f(ctx as *mut _);
        }
    }
}

fn set_sizing(on: bool) {
    if SIZING.swap(on, Ordering::AcqRel) != on {
        SIZING_CHANGED.store(true, Ordering::Release);
        wake();
    }
}

unsafe extern "system" fn wnd_proc(hwnd: *mut c_void, msg: u32, wparam: usize, lparam: isize) -> isize {
    let old = OLD_PROC.load(Ordering::Acquire);
    match msg {
        // Сигнал до того, как окно получит новый размер: интерфейс успевает спрятать панель.
        WM_SIZING => set_sizing(true),
        WM_EXITSIZEMOVE => set_sizing(false),
        _ => {}
    }
    let res = CallWindowProcW(old, hwnd, msg, wparam, lparam);
    if msg == WM_GETMINMAXINFO && lparam != 0 {
        let dpi = match GetDpiForWindow(hwnd) {
            0 => 96,
            d => d as i32,
        };
        let info = &mut *(lparam as *mut MinMaxInfo);
        info.min_track.x = info.min_track.x.max(MIN_W * dpi / 96);
        info.min_track.y = info.min_track.y.max(MIN_H * dpi / 96);
    }
    res
}

/// Подключает оконную процедуру CMP к окну mpv (один раз на окно).
pub fn install_hooks(hwnd: isize, waker: (FnWakeup, usize)) {
    WAKE_FN.store(waker.0 as usize, Ordering::Release);
    WAKE_CTX.store(waker.1, Ordering::Release);
    unsafe {
        let hwnd = hwnd as *mut c_void;
        // OLD_PROC запоминается до подмены: первое сообщение может прийти сразу после неё.
        let current = GetWindowLongPtrW(hwnd, GWLP_WNDPROC);
        let ours = wnd_proc as *const () as isize;
        if current == 0 || current == ours {
            return;
        }
        OLD_PROC.store(current, Ordering::Release);
        SetWindowLongPtrW(hwnd, GWLP_WNDPROC, ours);
    }
}

/// Если «тянут за край» изменилось с прошлого вызова — новое значение.
pub fn take_sizing_change() -> Option<bool> {
    if SIZING_CHANGED.swap(false, Ordering::AcqRel) {
        Some(SIZING.load(Ordering::Acquire))
    } else {
        None
    }
}
