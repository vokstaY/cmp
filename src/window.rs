//! Окно mpv: родитель для диалогов (raw-window-handle) и иконка CMP.
#![cfg(windows)]

use raw_window_handle::{
    DisplayHandle, HandleError, HasDisplayHandle, HasWindowHandle, RawDisplayHandle, RawWindowHandle,
    WindowHandle, Win32WindowHandle, WindowsDisplayHandle,
};
use std::ffi::c_void;
use std::num::NonZeroIsize;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicIsize, AtomicU64, AtomicUsize, Ordering};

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
    fn GetWindowRect(hwnd: *mut c_void, rect: *mut Rect) -> i32;
    fn GetClientRect(hwnd: *mut c_void, rect: *mut Rect) -> i32;
    fn IsZoomed(hwnd: *mut c_void) -> i32;
    fn IsIconic(hwnd: *mut c_void) -> i32;
    fn SetWindowPos(hwnd: *mut c_void, after: *mut c_void, x: i32, y: i32, cx: i32, cy: i32, flags: u32) -> i32;
    fn MonitorFromWindow(hwnd: *mut c_void, flags: u32) -> *mut c_void;
    fn GetMonitorInfoW(monitor: *mut c_void, info: *mut MonitorInfo) -> i32;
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
static HWND: AtomicIsize = AtomicIsize::new(0);
/// Пропорции картинки (f64 в битах; 0 — видео нет) и высота панели в пикселях.
static ASPECT_BITS: AtomicU64 = AtomicU64::new(0);
static PANEL: AtomicI32 = AtomicI32::new(0);

const WMSZ_LEFT: usize = 1;
const WMSZ_RIGHT: usize = 2;
const WMSZ_TOP: usize = 3;
const WMSZ_TOPLEFT: usize = 4;
const WMSZ_TOPRIGHT: usize = 5;
const WMSZ_BOTTOM: usize = 6;
const WMSZ_BOTTOMLEFT: usize = 7;
const SWP_NOMOVE: u32 = 0x0002;
const SWP_NOZORDER: u32 = 0x0004;
const SWP_NOACTIVATE: u32 = 0x0010;
const SWP_ASYNCWINDOWPOS: u32 = 0x4000;
const MONITOR_DEFAULTTONEAREST: u32 = 2;

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct Rect {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

#[repr(C)]
struct MonitorInfo {
    size: u32,
    monitor: Rect,
    work: Rect,
    flags: u32,
}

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
    if msg == WM_SIZING && lparam != 0 {
        keep_aspect(hwnd, wparam, &mut *(lparam as *mut Rect));
        return 1;
    }
    if msg == WM_GETMINMAXINFO && lparam != 0 {
        let info = &mut *(lparam as *mut MinMaxInfo);
        let (min_w, min_h) = min_size(hwnd);
        info.min_track.x = info.min_track.x.max(min_w);
        info.min_track.y = info.min_track.y.max(min_h);
    }
    res
}

fn dpi(hwnd: *mut c_void) -> i32 {
    match unsafe { GetDpiForWindow(hwnd) } {
        0 => 96,
        d => d as i32,
    }
}

/// Толщина рамки и заголовка: разница между внешним размером окна и клиентской областью.
fn frame(hwnd: *mut c_void) -> (i32, i32) {
    let (mut w, mut c) = (Rect::default(), Rect::default());
    unsafe {
        GetWindowRect(hwnd, &mut w);
        GetClientRect(hwnd, &mut c);
    }
    ((w.right - w.left) - (c.right - c.left), (w.bottom - w.top) - (c.bottom - c.top))
}

fn aspect() -> Option<f64> {
    let a = f64::from_bits(ASPECT_BITS.load(Ordering::Acquire));
    (a > 0.1 && a < 10.0).then_some(a)
}

/// Минимальный внешний размер окна. С видео минимальная высота — та, что получается
/// из минимальной ширины и пропорций (иначе широкое кино нельзя было бы сжать
/// до 600 по ширине, не нарушив пропорции).
fn min_size(hwnd: *mut c_void) -> (i32, i32) {
    let d = dpi(hwnd);
    let (min_w, mut min_h) = (MIN_W * d / 96, MIN_H * d / 96);
    if let Some(a) = aspect() {
        let (fw, fh) = frame(hwnd);
        let by_aspect = ((min_w - fw).max(1) as f64 / a).round() as i32 + PANEL.load(Ordering::Acquire) + fh;
        min_h = min_h.min(by_aspect);
    }
    (min_w, min_h)
}

/// Внешний размер окна, в котором видео с пропорциями `a` занимает ширину клиентской
/// области `cw`, а под ним — панель.
fn outer_for_width(hwnd: *mut c_void, a: f64, cw: f64) -> (i32, i32) {
    let (fw, fh) = frame(hwnd);
    let panel = PANEL.load(Ordering::Acquire);
    let min_cw = (MIN_W * dpi(hwnd) / 96 - fw).max(1) as f64;
    let cw = cw.max(min_cw).round();
    (cw as i32 + fw, (cw / a).round() as i32 + panel + fh)
}

/// Окно тянут за край или угол: подгоняем вторую сторону так, чтобы видео
/// заполняло окно без чёрных полос (как keepaspect-window в mpv и в MPC-HC).
fn keep_aspect(hwnd: *mut c_void, edge: usize, r: &mut Rect) {
    let Some(a) = aspect() else { return };
    let (fw, fh) = frame(hwnd);
    let panel = PANEL.load(Ordering::Acquire);
    let cw = (r.right - r.left - fw) as f64;
    let vh = (r.bottom - r.top - fh - panel) as f64;
    let by_width = match edge {
        WMSZ_LEFT | WMSZ_RIGHT => true,
        WMSZ_TOP | WMSZ_BOTTOM => false,
        // угол: берём сторону, которая даёт окно побольше, чтобы оно шло за курсором
        _ => cw / a >= vh,
    };
    let cw = if by_width { cw } else { vh.max(1.0) * a };
    let (w, h) = outer_for_width(hwnd, a, cw);
    if matches!(edge, WMSZ_LEFT | WMSZ_TOPLEFT | WMSZ_BOTTOMLEFT) {
        r.left = r.right - w;
    } else {
        r.right = r.left + w;
    }
    if matches!(edge, WMSZ_TOP | WMSZ_TOPLEFT | WMSZ_TOPRIGHT) {
        r.top = r.bottom - h;
    } else {
        r.bottom = r.top + h;
    }
}

/// Новые пропорции видео (другой файл, смена соотношения сторон) или высота панели.
/// Обычное окно сразу подгоняется по высоте под новые пропорции, чтобы не было полос.
pub fn set_geometry(aspect: f64, panel: i32, windowed: bool) {
    let aspect_changed = ASPECT_BITS.swap(aspect.to_bits(), Ordering::AcqRel) != aspect.to_bits();
    let panel_changed = PANEL.swap(panel, Ordering::AcqRel) != panel;
    let changed = aspect_changed || panel_changed;
    let hwnd = HWND.load(Ordering::Acquire) as *mut c_void;
    let Some(a) = self::aspect() else { return };
    if !changed || !windowed || hwnd.is_null() || SIZING.load(Ordering::Acquire) {
        return;
    }
    unsafe {
        if IsZoomed(hwnd) != 0 || IsIconic(hwnd) != 0 {
            return;
        }
        let mut r = Rect::default();
        GetWindowRect(hwnd, &mut r);
        let (fw, _) = frame(hwnd);
        let (mut w, mut h) = outer_for_width(hwnd, a, (r.right - r.left - fw) as f64);
        // Не вылезаем за рабочую область монитора: если окно не помещается по высоте,
        // уменьшаем его по ширине.
        let mut mi = MonitorInfo { size: std::mem::size_of::<MonitorInfo>() as u32, monitor: Rect::default(), work: Rect::default(), flags: 0 };
        if GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mut mi) != 0 {
            let work_h = mi.work.bottom - mi.work.top;
            if h > work_h {
                let (_, fh) = frame(hwnd);
                let vh = (work_h - fh - PANEL.load(Ordering::Acquire)).max(1) as f64;
                (w, h) = outer_for_width(hwnd, a, vh * a);
            }
        }
        if w != r.right - r.left || h != r.bottom - r.top {
            // Асинхронно: окно принадлежит потоку mpv, ждать его здесь незачем.
            SetWindowPos(hwnd, std::ptr::null_mut(), 0, 0, w, h, SWP_NOZORDER | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS | SWP_NOMOVE);
        }
    }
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
        HWND.store(hwnd as isize, Ordering::Release);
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
