// Без консольного окна в release-сборке.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod formats;
mod mpv;
#[cfg_attr(not(windows), allow(dead_code))]
mod window;
#[cfg(windows)]
mod register;

use formats::{is_audio, is_video, AUDIO_EXTS, SUB_EXTS, VIDEO_EXTS};
use mpv::{Event, Mpv};
use std::fs;
use std::path::{Path, PathBuf};

pub const APP_TITLE: &str = "Casual Media Player";

/// Пользовательские настройки: создаются один раз, дальше их можно править руками.
const DEFAULT_MPV_CONF: &str = include_str!("../assets/mpv.conf");
const DEFAULT_INPUT_CONF: &str = include_str!("../assets/input.conf");
/// Интерфейс плеера. Перезаписывается при каждом запуске, чтобы всегда совпадать с версией exe.
const UI_SCRIPT: &str = include_str!("../scripts/cmp_ui.lua");

/// Подпапки рядом с видео, из которых mpv сам подключает озвучки и субтитры с тем же
/// именем, что у видео (audio-file-auto / sub-auto = fuzzy).
/// Каждая папка — один раз: в Windows регистр в путях не важен, и «RUS Sound» вместе
/// с «Rus Sound» подключали один и тот же файл дважды.
const AUDIO_DIRS: &[&str] = &[
    "Sound", "Sounds", "Audio", "Audios", "Dub", "Voice",
    "Rus Sound", "Rus Sounds", "Rus Audio", "Rus Dub",
    "Ukr Sound", "Ukr Sounds", "Ukr Audio", "Ukr Dub",
    "Eng Sound", "Eng Sounds", "Eng Audio",
    "Sound/Rus", "Sound/Ukr", "Sound/Eng", "Sounds/Rus", "Sounds/Ukr", "Sounds/Eng",
];
const SUB_DIRS: &[&str] = &[
    "Subs", "Subtitles", "Sub", "Rus Subs", "Rus Sub", "Ukr Subs", "Ukr Sub", "Eng Subs", "Eng Sub",
    "Subs/Rus", "Subs/Ukr", "Subs/Eng",
];

fn main() {
    if let Err(e) = run() {
        eprintln!("{e}");
        error_box(&e);
        std::process::exit(1);
    }
}

fn error_box(text: &str) {
    rfd::MessageDialog::new()
        .set_title(APP_TITLE)
        .set_level(rfd::MessageLevel::Error)
        .set_description(text)
        .show();
}

fn run() -> Result<(), String> {
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf))
        .unwrap_or_else(|| PathBuf::from("."));

    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|a| a.to_string_lossy().into_owned())
        .collect();

    // Служебные ключи для регистрации в Windows (без открытия окна).
    #[cfg(windows)]
    match args.first().map(String::as_str) {
        Some("--register") => return register::register().map(|_| register::open_default_apps()),
        Some("--unregister") => return register::unregister(),
        _ => {}
    }

    let config_dir = pick_config_dir(&exe_dir);
    let ui_script = write_configs(&config_dir)?;

    let mpv = Mpv::load(&exe_dir)?;

    // Базовые вещи, без которых плеер не работает. Всё остальное — в mpv.conf.
    mpv.set_option("config-dir", &config_dir.to_string_lossy())?;
    mpv.set_option("config", "yes")?;
    mpv.set_option("load-scripts", "yes")?; // свои .lua можно класть в scripts\
    mpv.set_option("scripts", &ui_script.to_string_lossy())?;
    mpv.set_option("input-default-bindings", "yes")?;
    mpv.set_option("input-vo-keyboard", "yes")?;
    mpv.set_option("osc", "no")?; // вместо стандартной панели — наша (cmp_ui.lua)
    mpv.set_option("osd-bar", "no")?;
    mpv.set_option("idle", "yes")?; // не закрываться без файла
    mpv.set_option("force-window", "yes")?; // показывать окно сразу
    mpv.set_option("terminal", "no")?;
    // scaletempo2 по умолчанию глушит звук ниже 0.25x и выше 4x. Расширяем диапазон,
    // чтобы звук был на всех скоростях CMP (0.1x … 5x).
    mpv.set_option("af", "scaletempo2=min-speed=0.05:max-speed=8")?;
    // Меню по ПКМ строит cmp_ui.lua, стандартное английское меню mpv не нужно.
    mpv.set_option("script-opts", "select-populate_menu_data=no")?;
    // Размер окна при смене файла не прыгает под размер видео: пропорции окна
    // подгоняет CMP (window.rs), сохраняя ширину, которую выбрал пользователь.
    let _ = mpv.set_option("auto-window-resize", "no");
    mpv.initialize()?;
    // Ставится после чтения mpv.conf, чтобы перекрыть значения из старых конфигов:
    // громкость до 200% и общая для всех файлов (не сохраняется в позиции просмотра).
    let _ = mpv.command(&["set", "volume-max", "200"]);
    let _ = mpv.command(&["set", "watch-later-options", "start,speed,sub-delay,audio-delay"]);
    // Список папок задаётся здесь, а не в mpv.conf: mpv.conf пишется один раз, и в старых
    // установках там остались дубли вида «RUS Sound;Rus Sound».
    for (opt, dirs) in [("audio-file-paths", AUDIO_DIRS), ("sub-file-paths", SUB_DIRS)] {
        let _ = mpv.command(&["change-list", opt, "clr", ""]);
        for dir in dirs {
            let _ = mpv.command(&["change-list", opt, "append", dir]);
        }
    }

    load_files(&mpv, args, false);

    // libmpv ставит окну свою иконку (из libmpv-2.dll), поэтому, как только окно
    // появится, заменяем её на иконку CMP из ресурсов exe.
    let mut icon_hwnd: i64 = 0;
    let mut system_dark: Option<bool> = None;
    loop {
        let wid = mpv.get_property("window-id").and_then(|v| v.parse::<i64>().ok()).unwrap_or(0);
        if wid != 0 && wid != icon_hwnd {
            #[cfg(windows)]
            {
                window::set_icon(wid as isize);
                window::install_hooks(wid as isize, mpv.waker());
            }
            icon_hwnd = wid;
        }
        // Окно тянут за край: интерфейс прячет панель до конца изменения размера.
        #[cfg(windows)]
        if let Some(on) = window::take_sizing_change() {
            let _ = mpv.command(&["set", "user-data/cmp/sizing", if on { "yes" } else { "no" }]);
        }
        publish_system_theme(&mpv, &mut system_dark);
        let timeout = if icon_hwnd == 0 { 0.1 } else { 1.0 };
        match mpv.wait_event(timeout) {
            Event::Shutdown => break,
            Event::ClientMessage(msg) => handle_message(&mpv, &msg),
            Event::Other => {}
        }
    }
    Ok(())
}

/// Сообщает интерфейсу, тёмная ли сейчас тема Windows (проверяется раз в секунду,
/// так что смена темы в «Параметрах» подхватывается без перезапуска).
fn publish_system_theme(mpv: &Mpv, last: &mut Option<bool>) {
    let dark = system_dark_mode();
    if *last != Some(dark) {
        *last = Some(dark);
        let _ = mpv.command(&["set", "user-data/cmp/system-dark", if dark { "yes" } else { "no" }]);
    }
}

#[cfg(windows)]
fn system_dark_mode() -> bool {
    use winreg::enums::HKEY_CURRENT_USER;
    winreg::RegKey::predef(HKEY_CURRENT_USER)
        .open_subkey(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize")
        .and_then(|k| k.get_value::<u32, _>("AppsUseLightTheme"))
        .map(|light| light == 0)
        .unwrap_or(false)
}

#[cfg(not(windows))]
fn system_dark_mode() -> bool {
    std::env::var("CMP_DARK").is_ok() // для проверки вне Windows
}

fn handle_message(mpv: &Mpv, msg: &[String]) {
    match msg.first().map(String::as_str) {
        // Пропорции видео и высота панели от cmp_ui.lua: окно держит их при ресайзе.
        Some("cmp-geometry") => {
            #[cfg(windows)]
            {
                let aspect = msg.get(1).and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0);
                let panel = msg.get(2).and_then(|v| v.parse::<i32>().ok()).unwrap_or(0);
                let windowed = mpv.get_property("fullscreen").as_deref() != Some("yes");
                window::set_geometry(aspect, panel, windowed);
            }
        }
        Some("cmp-open") => {
            if let Some(files) = pick(mpv, tr(mpv, "Видео и аудио", "Video and audio"), &all_media_exts(), tr(mpv, "Открыть файлы", "Open files")) {
                load_files(mpv, files, false);
            }
        }
        Some("cmp-add") => {
            if let Some(files) = pick(mpv, tr(mpv, "Видео и аудио", "Video and audio"), &all_media_exts(), tr(mpv, "Добавить в плейлист", "Add to playlist")) {
                load_files(mpv, files, true);
            }
        }
        Some("cmp-add-audio") => {
            if let Some(files) = pick(mpv, tr(mpv, "Аудио", "Audio"), AUDIO_EXTS, tr(mpv, "Добавить аудиодорожку", "Add audio track")) {
                for (i, f) in files.iter().enumerate() {
                    let flag = if i == 0 { "select" } else { "auto" };
                    // через cmp_ui.lua: уже подключённый файл не добавляется второй раз
                    report(mpv, mpv.command(&["script-message-to", "cmp_ui", "add-ext", "audio", f, flag]));
                }
            }
        }
        Some("cmp-add-sub") => {
            if let Some(files) = pick(mpv, tr(mpv, "Субтитры", "Subtitles"), SUB_EXTS, tr(mpv, "Добавить субтитры", "Add subtitles")) {
                for (i, f) in files.iter().enumerate() {
                    let flag = if i == 0 { "select" } else { "auto" };
                    report(mpv, mpv.command(&["script-message-to", "cmp_ui", "add-ext", "sub", f, flag]));
                }
            }
        }
        Some("cmp-register") => register_default(mpv),
        _ => {}
    }
}

#[cfg(windows)]
fn register_default(mpv: &Mpv) {
    match register::register() {
        Ok(()) => {
            show_osd(mpv, tr(mpv, "Выберите CMP в открывшемся окне «Приложения по умолчанию»", "Choose CMP in the Default apps window"));
            register::open_default_apps();
        }
        Err(e) => show_osd(mpv, &e),
    }
}

#[cfg(not(windows))]
fn register_default(mpv: &Mpv) {
    show_osd(mpv, tr(mpv, "Работает только в Windows", "Windows only"));
}

/// Загружает файлы. Видео ставятся перед аудио: если вместе с серией выбрана
/// отдельная озвучка, первой запустится серия, а озвучку подцепит cmp_ui.lua.
fn load_files(mpv: &Mpv, mut files: Vec<String>, append: bool) {
    files.sort_by_key(|f| (!is_video(f), is_audio(f)));
    for (i, f) in files.iter().enumerate() {
        let mode = if append || i > 0 { "append-play" } else { "replace" };
        report(mpv, mpv.command(&["loadfile", f, mode]));
    }
}

fn all_media_exts() -> Vec<&'static str> {
    VIDEO_EXTS.iter().chain(AUDIO_EXTS).copied().collect()
}

/// Текст на языке интерфейса (язык выбирается в меню и хранится в cmp_ui.lua).
fn tr(mpv: &Mpv, ru: &'static str, en: &'static str) -> &'static str {
    // Строковые user-data libmpv отдаёт в кавычках ("en"), поэтому снимаем их.
    if mpv.get_property("user-data/cmp/lang").as_deref().map(|v| v.trim_matches('"')) == Some("en") {
        en
    } else {
        ru
    }
}

fn pick(mpv: &Mpv, filter_name: &str, exts: &[&str], title: &str) -> Option<Vec<String>> {
    #[allow(unused_mut)]
    let mut dialog = rfd::FileDialog::new()
        .set_title(title)
        .add_filter(filter_name, exts)
        .add_filter(tr(mpv, "Все файлы", "All files"), &["*"]);
    // Диалог принадлежит окну плеера: не потеряется за ним и в полноэкранном режиме.
    #[cfg(windows)]
    if let Some(parent) = mpv.get_property("window-id").and_then(|id| id.parse::<i64>().ok()) {
        dialog = dialog.set_parent(&window::Parent(parent as isize));
    }
    let paths = dialog.pick_files()?;
    Some(paths.iter().map(|p| p.to_string_lossy().into_owned()).collect())
}

fn report(mpv: &Mpv, r: Result<(), String>) {
    if let Err(e) = r {
        show_osd(mpv, &e);
    }
}

fn show_osd(mpv: &Mpv, text: &str) {
    let _ = mpv.command(&["show-text", text, "4000"]);
}

/// Портативный режим, если рядом с exe можно писать; иначе %APPDATA%\CMP
/// (например, когда плеер лежит в Program Files).
fn pick_config_dir(exe_dir: &Path) -> PathBuf {
    let portable = exe_dir.join("portable_config");
    if fs::create_dir_all(&portable).is_ok() && fs::write(portable.join(".write-test"), b"").is_ok() {
        let _ = fs::remove_file(portable.join(".write-test"));
        return portable;
    }
    std::env::var_os("APPDATA")
        .map(|a| PathBuf::from(a).join("CMP"))
        .unwrap_or(portable)
}

fn write_configs(dir: &Path) -> Result<PathBuf, String> {
    let core = dir.join("cmp-core");
    fs::create_dir_all(&core).map_err(|e| format!("Не удалось создать {}: {e}", core.display()))?;
    let _ = fs::create_dir_all(dir.join("scripts"));
    for (name, content) in [("mpv.conf", DEFAULT_MPV_CONF), ("input.conf", DEFAULT_INPUT_CONF)] {
        let path = dir.join(name);
        if !path.exists() {
            let _ = fs::write(path, content);
        }
    }
    let ui = core.join("cmp_ui.lua");
    if fs::read_to_string(&ui).ok().as_deref() != Some(UI_SCRIPT) {
        fs::write(&ui, UI_SCRIPT).map_err(|e| format!("Не удалось записать {}: {e}", ui.display()))?;
    }
    Ok(ui)
}
