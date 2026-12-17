//! Расширения файлов, которые плеер понимает (для диалогов и ассоциаций в Windows).

pub const VIDEO_EXTS: &[&str] = &[
    "mkv", "mp4", "m4v", "avi", "mov", "webm", "wmv", "flv", "ts", "m2ts", "mts", "mpg", "mpeg",
    "3gp", "ogv", "vob", "divx", "asf", "rmvb", "f4v",
];
pub const AUDIO_EXTS: &[&str] = &[
    "mka", "mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "wma", "ac3", "eac3", "dts", "thd",
    "ape", "alac", "aiff",
];
pub const SUB_EXTS: &[&str] = &["srt", "ass", "ssa", "sub", "vtt", "sup", "idx", "smi"];

fn ext(path: &str) -> String {
    std::path::Path::new(path)
        .extension()
        .map(|e| e.to_string_lossy().to_ascii_lowercase())
        .unwrap_or_default()
}

pub fn is_video(path: &str) -> bool {
    VIDEO_EXTS.contains(&ext(path).as_str())
}

pub fn is_audio(path: &str) -> bool {
    AUDIO_EXTS.contains(&ext(path).as_str())
}
