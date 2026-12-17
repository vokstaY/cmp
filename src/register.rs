//! Регистрация CMP в «Приложениях по умолчанию» Windows (только для текущего пользователя,
//! права администратора не нужны).
//!
//! Начиная с Windows 8 программа не может сама назначить себя плеером по умолчанию —
//! Windows это запрещает. Можно только зарегистрироваться как кандидат и открыть
//! окно настроек, где пользователь выбирает CMP одним кликом.

use crate::formats::{AUDIO_EXTS, VIDEO_EXTS};
use std::ffi::c_void;
use winreg::enums::HKEY_CURRENT_USER;
use winreg::RegKey;

const APP_KEY: &str = r"Software\CMP";
const CAPS_KEY: &str = r"Software\CMP\Capabilities";
const PROGID_VIDEO: &str = "CMP.Video";
const PROGID_AUDIO: &str = "CMP.Audio";

#[link(name = "shell32")]
extern "system" {
    fn SHChangeNotify(event_id: i32, flags: u32, item1: *const c_void, item2: *const c_void);
    fn ShellExecuteW(
        hwnd: *mut c_void,
        op: *const u16,
        file: *const u16,
        params: *const u16,
        dir: *const u16,
        show: i32,
    ) -> *mut c_void;
}
#[link(name = "kernel32")]
extern "system" {
    // Есть начиная с Windows 8. Для обычного exe возвращает APPMODEL_ERROR_NO_APPLICATION.
    fn GetCurrentApplicationUserModelId(len: *mut u32, buf: *mut u16) -> i32;
}
const SW_SHOWNORMAL: i32 = 1;
const SHCNE_ASSOCCHANGED: i32 = 0x0800_0000;

fn err(e: std::io::Error) -> String {
    format!("Ошибка реестра: {e}")
}

/// AUMID пакета, если CMP запущен как MSIX-пакет (версия из Microsoft Store), иначе None.
///
/// В пакете запись в HKCU виртуализирована и в систему не попадает, а ассоциации
/// с файлами объявлены в AppxManifest.xml — Windows регистрирует их сама при установке.
pub fn package_aumid() -> Option<String> {
    let mut buf = [0u16; 512];
    let mut len = buf.len() as u32;
    let rc = unsafe { GetCurrentApplicationUserModelId(&mut len, buf.as_mut_ptr()) };
    if rc != 0 || len == 0 {
        return None;
    }
    let end = buf.iter().position(|&c| c == 0).unwrap_or(len as usize);
    Some(String::from_utf16_lossy(&buf[..end]))
}

pub fn register() -> Result<(), String> {
    if package_aumid().is_some() {
        return Ok(());
    }
    let exe = std::env::current_exe().map_err(err)?;
    let exe = exe.to_string_lossy();
    let open_cmd = format!("\"{exe}\" \"%1\"");
    let icon = format!("\"{exe}\",0");
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);

    // ProgID: как открывать файлы и какой у них значок.
    for (progid, name) in [(PROGID_VIDEO, "Видео (CMP)"), (PROGID_AUDIO, "Аудио (CMP)")] {
        let (k, _) = hkcu.create_subkey(format!(r"Software\Classes\{progid}")).map_err(err)?;
        k.set_value("", &name).map_err(err)?;
        let (di, _) = k.create_subkey("DefaultIcon").map_err(err)?;
        di.set_value("", &icon).map_err(err)?;
        let (cmd, _) = k.create_subkey(r"shell\open\command").map_err(err)?;
        cmd.set_value("", &open_cmd).map_err(err)?;
    }

    // Applications\CMP.exe — пункт в «Открыть с помощью».
    let (app, _) = hkcu.create_subkey(r"Software\Classes\Applications\CMP.exe").map_err(err)?;
    app.set_value("FriendlyAppName", &"CMP").map_err(err)?;
    let (cmd, _) = app.create_subkey(r"shell\open\command").map_err(err)?;
    cmd.set_value("", &open_cmd).map_err(err)?;
    let (types, _) = app.create_subkey("SupportedTypes").map_err(err)?;

    // Capabilities — то, что показывает окно «Приложения по умолчанию».
    let (caps, _) = hkcu.create_subkey(CAPS_KEY).map_err(err)?;
    caps.set_value("ApplicationName", &"CMP").map_err(err)?;
    caps.set_value("ApplicationDescription", &"Casual Media Player").map_err(err)?;
    caps.set_value("ApplicationIcon", &icon).map_err(err)?;
    let (assoc, _) = caps.create_subkey("FileAssociations").map_err(err)?;

    let all = VIDEO_EXTS.iter().map(|e| (e, PROGID_VIDEO)).chain(AUDIO_EXTS.iter().map(|e| (e, PROGID_AUDIO)));
    for (ext, progid) in all {
        let dot = format!(".{ext}");
        assoc.set_value(&dot, &progid).map_err(err)?;
        types.set_value(&dot, &"").map_err(err)?;
        let (owp, _) = hkcu
            .create_subkey(format!(r"Software\Classes\{dot}\OpenWithProgids"))
            .map_err(err)?;
        owp.set_value(progid, &"").map_err(err)?;
    }

    let (reg_apps, _) = hkcu.create_subkey(r"Software\RegisteredApplications").map_err(err)?;
    reg_apps.set_value("CMP", &CAPS_KEY).map_err(err)?;

    notify_shell();
    Ok(())
}

pub fn unregister() -> Result<(), String> {
    if package_aumid().is_some() {
        return Ok(());
    }
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let _ = hkcu.delete_subkey_all(APP_KEY);
    let _ = hkcu.delete_subkey_all(r"Software\Classes\Applications\CMP.exe");
    for progid in [PROGID_VIDEO, PROGID_AUDIO] {
        let _ = hkcu.delete_subkey_all(format!(r"Software\Classes\{progid}"));
    }
    for ext in VIDEO_EXTS.iter().chain(AUDIO_EXTS) {
        if let Ok(k) = hkcu.open_subkey_with_flags(
            format!(r"Software\Classes\.{ext}\OpenWithProgids"),
            winreg::enums::KEY_SET_VALUE,
        ) {
            let _ = k.delete_value(PROGID_VIDEO);
            let _ = k.delete_value(PROGID_AUDIO);
        }
    }
    if let Ok(k) = hkcu.open_subkey_with_flags(r"Software\RegisteredApplications", winreg::enums::KEY_SET_VALUE) {
        let _ = k.delete_value("CMP");
    }
    notify_shell();
    Ok(())
}

fn notify_shell() {
    unsafe { SHChangeNotify(SHCNE_ASSOCCHANGED, 0, std::ptr::null(), std::ptr::null()) };
}

/// Открывает «Параметры → Приложения по умолчанию» сразу на странице CMP
/// (в Windows 10 параметр registeredAppUser игнорируется и откроется общий список).
pub fn open_default_apps() {
    // ms-settings: — это URI, его открывает ShellExecute. explorer.exe с таким аргументом
    // вместо настроек показывает папку.
    // У пакета (Store) своя страница по AUMID, у обычного exe — по имени из RegisteredApplications.
    let uri = match package_aumid() {
        Some(aumid) => wide(&format!("ms-settings:defaultapps?registeredAUMID={aumid}")),
        None => wide("ms-settings:defaultapps?registeredAppUser=CMP"),
    };
    let verb = wide("open");
    let code = unsafe {
        ShellExecuteW(std::ptr::null_mut(), verb.as_ptr(), uri.as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOWNORMAL)
    };
    if (code as isize) <= 32 {
        let uri = wide("ms-settings:defaultapps");
        unsafe {
            ShellExecuteW(std::ptr::null_mut(), verb.as_ptr(), uri.as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOWNORMAL)
        };
    }
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}
