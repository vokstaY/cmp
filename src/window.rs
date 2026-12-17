//! Окно mpv: родитель для диалогов (raw-window-handle) и иконка CMP.
#![cfg(windows)]

use raw_window_handle::{
    DisplayHandle, HandleError, HasDisplayHandle, HasWindowHandle, RawDisplayHandle, RawWindowHandle,
    WindowHandle, Win32WindowHandle, WindowsDisplayHandle,
};
use std::ffi::c_void;
use std::num::NonZeroIsize;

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
