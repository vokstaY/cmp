-- CMP: интерфейс плеера поверх libmpv.
--   * светло-серая панель снизу (перемотка, play/pause, пред./след., громкость, полный экран)
--   * меню по правому клику (аудиодорожка, субтитры, аудиоустройство, соотношение сторон, скорость)
--   * скорость 0.1x … 5x
--   * подключение отдельной озвучки к видео (аниме-релизы с внешней аудиодорожкой)
--
-- Файл встроен в CMP.exe и перезаписывается при каждом запуске — правки сюда не сохранятся.

local mp = require "mp"
local utils = require "mp.utils"

---------------------------------------------------------------------------
-- Оформление
---------------------------------------------------------------------------

local PALETTES = {
    light = {
        bar     = "ECECEC", -- фон панели
        line    = "CDCDCD", -- линия над панелью
        text    = "2E2E2E",
        time    = "000000", -- время слева и справа от полосы
        subtle  = "6A6A6A",
        track   = "C8C8C8", -- пустая часть полосы
        cache   = "A9A9A9", -- уже загруженная часть
        accent  = "2B79F0",
        hover   = "DCDCDC", -- подсветка кнопки под курсором
        pill    = "DEDEDE", -- фон значка скорости
        knob    = "FFFFFF",
        tipbg   = "2E2E2E",
        tiptext = "FFFFFF",
    },
    dark = {
        bar     = "1F1F1F",
        line    = "333333",
        text    = "DADADA",
        time    = "F0F0F0",
        subtle  = "9A9A9A",
        track   = "474747",
        cache   = "6B6B6B",
        accent  = "4C95FF",
        hover   = "333333",
        pill    = "383838",
        knob    = "F2F2F2",
        tipbg   = "E8E8E8",
        tiptext = "111111",
    },
}

-- Текущие цвета. Таблица заполняется в apply_theme() и меняется на месте.
local C = {}
for k, v in pairs(PALETTES.light) do C[k] = v end

local FONT = "Segoe UI"
local HIDE_DELAY = 2.0     -- через сколько секунд прятать панель в полноэкранном режиме
local DBL_CLICK = 0.25     -- окно двойного клика для паузы по клику

local SPEEDS = { 0.1 }
for i = 1, 20 do SPEEDS[#SPEEDS + 1] = i * 0.25 end -- 0.25 … 5.0

local VIDEO_EXT = {}
for e in ("mkv mp4 m4v avi mov webm wmv flv ts m2ts mts mpg mpeg 3gp ogv vob divx asf rmvb f4v"):gmatch("%S+") do
    VIDEO_EXT[e] = true
end
local AUDIO_EXT = {}
for e in ("mka mp3 flac m4a aac ogg opus wav wma ac3 eac3 dts thd ape alac aiff"):gmatch("%S+") do
    AUDIO_EXT[e] = true
end

---------------------------------------------------------------------------
-- Состояние
---------------------------------------------------------------------------

local overlay = mp.create_osd_overlay("ass-events")
local st = {
    w = 0, h = 0, scale = 1,
    mx = -1, my = -1, hover = false,
    last_move = 0,
    dragging = nil,       -- "seek" | "vol"
    pressed = nil,        -- кнопка, на которой нажали мышь
    down_outside = false,
    click_timer = nil,
    dbl_time = 0,
    elements = {},
    bar_top = 1e9,
    visible = true,
    dirty = true,
    margin = -1,
}

local function now() return mp.get_time() end
local function clamp(v, a, b) return math.max(a, math.min(b, v)) end

local function color(hex)
    return "&H" .. hex:sub(5, 6) .. hex:sub(3, 4) .. hex:sub(1, 2) .. "&"
end

local function esc(s)
    s = tostring(s or "")
    return (s:gsub("\\", "\\\226\129\160"):gsub("{", "\\{"):gsub("}", "\\}"):gsub("\n", " "))
end

local function fmt_time(sec, long)
    if not sec or sec < 0 then sec = 0 end
    sec = math.floor(sec)
    local h, m, s = math.floor(sec / 3600), math.floor(sec / 60) % 60, sec % 60
    if long or h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
    return string.format("%02d:%02d", m, s)
end

local function fmt_speed(v)
    return (string.format("%.2f", v):gsub("0+$", ""):gsub("%.$", "")) .. "x"
end

local function ext_of(path)
    return (path:match("%.([^%.\\/]+)$") or ""):lower()
end

local function norm(path)
    return (path or ""):gsub("\\", "/"):lower()
end

local function stem(path)
    local name = path:gsub("\\", "/"):match("([^/]+)$") or path
    return (name:gsub("%.[^%.]+$", "")):lower()
end

---------------------------------------------------------------------------
-- Рисование (ASS). Все координаты — пиксели окна.
---------------------------------------------------------------------------

local out = {}

local function shape(col, path, alpha)
    out[#out + 1] = string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\blur0\\1c%s\\1a&H%s&\\p1}%s{\\p0}",
        color(col), alpha or "00", path)
end

local function n(v) return string.format("%.1f", v) end

local function rect_path(x, y, w, h)
    return "m " .. n(x) .. " " .. n(y) .. " l " .. n(x + w) .. " " .. n(y) .. " " ..
        n(x + w) .. " " .. n(y + h) .. " " .. n(x) .. " " .. n(y + h)
end

local function rrect_path(x, y, w, h, r)
    r = math.min(r, w / 2, h / 2)
    if r <= 0.5 then return rect_path(x, y, w, h) end
    local k = r * 0.4477 -- 1 - 0.5523 (кривая Безье ~ четверть окружности)
    local x2, y2 = x + w, y + h
    return table.concat({
        "m", n(x + r), n(y),
        "l", n(x2 - r), n(y),
        "b", n(x2 - k), n(y), n(x2), n(y + k), n(x2), n(y + r),
        "l", n(x2), n(y2 - r),
        "b", n(x2), n(y2 - k), n(x2 - k), n(y2), n(x2 - r), n(y2),
        "l", n(x + r), n(y2),
        "b", n(x + k), n(y2), n(x), n(y2 - k), n(x), n(y2 - r),
        "l", n(x), n(y + r),
        "b", n(x), n(y + k), n(x + k), n(y), n(x + r), n(y),
    }, " ")
end

local function circle_path(cx, cy, r)
    return rrect_path(cx - r, cy - r, 2 * r, 2 * r, r)
end

-- Многоугольник по точкам в «единицах иконки» относительно центра (cx, cy).
local function poly_path(cx, cy, u, pts)
    local p = { "m", n(cx + pts[1] * u), n(cy + pts[2] * u), "l" }
    for i = 3, #pts, 2 do
        p[#p + 1] = n(cx + pts[i] * u)
        p[#p + 1] = n(cy + pts[i + 1] * u)
    end
    return table.concat(p, " ")
end

local function arc_band(cx, cy, u, r1, r2, a0, a1)
    local pts, steps = {}, 10
    for i = 0, steps do
        local a = math.rad(a0 + (a1 - a0) * i / steps)
        pts[#pts + 1] = math.cos(a) * r2; pts[#pts + 1] = math.sin(a) * r2
    end
    for i = steps, 0, -1 do
        local a = math.rad(a0 + (a1 - a0) * i / steps)
        pts[#pts + 1] = math.cos(a) * r1; pts[#pts + 1] = math.sin(a) * r1
    end
    return poly_path(cx, cy, u, pts)
end

local function text(x, y, an, size, col, s)
    out[#out + 1] = string.format("{\\an%d\\pos(%s,%s)\\fn%s\\fs%s\\bord0\\shad0\\1c%s}%s",
        an, n(x), n(y), FONT, n(size), color(col), esc(s))
end

-- Иконки рисуются в квадрате 24×24 «единиц», u — размер единицы в пикселях.
local ICONS = {
    play = function(cx, cy, u, col)
        shape(col, poly_path(cx, cy, u, { -5, -8, 8, 0, -5, 8 }))
    end,
    pause = function(cx, cy, u, col)
        shape(col, rrect_path(cx - 7 * u, cy - 8 * u, 5 * u, 16 * u, 1 * u))
        shape(col, rrect_path(cx + 2 * u, cy - 8 * u, 5 * u, 16 * u, 1 * u))
    end,
    prev = function(cx, cy, u, col)
        shape(col, rrect_path(cx - 8 * u, cy - 7 * u, 2.6 * u, 14 * u, 0.8 * u))
        shape(col, poly_path(cx, cy, u, { 8, -7, -4.5, 0, 8, 7 }))
    end,
    next = function(cx, cy, u, col)
        shape(col, rrect_path(cx + 5.4 * u, cy - 7 * u, 2.6 * u, 14 * u, 0.8 * u))
        shape(col, poly_path(cx, cy, u, { -8, -7, 4.5, 0, -8, 7 }))
    end,
    fullscreen = function(cx, cy, u, col)
        local t = 2.2
        for _, s in ipairs({ { -1, -1 }, { 1, -1 }, { 1, 1 }, { -1, 1 } }) do
            local sx, sy = s[1], s[2]
            shape(col, poly_path(cx, cy, u, {
                9 * sx, 9 * sy, 3 * sx, 9 * sy, 3 * sx, (9 - t) * sy,
                (9 - t) * sx, (9 - t) * sy, (9 - t) * sx, 3 * sy, 9 * sx, 3 * sy,
            }))
        end
    end,
    windowed = function(cx, cy, u, col)
        local t = 2.2
        for _, s in ipairs({ { -1, -1 }, { 1, -1 }, { 1, 1 }, { -1, 1 } }) do
            local sx, sy = s[1], s[2]
            shape(col, poly_path(cx, cy, u, {
                3 * sx, 9 * sy, 3 * sx, 3 * sy, 9 * sx, 3 * sy,
                9 * sx, (3 + t) * sy, (3 + t) * sx, (3 + t) * sy, (3 + t) * sx, 9 * sy,
            }))
        end
    end,
    volume = function(cx, cy, u, col, level, muted)
        shape(col, poly_path(cx, cy, u, { -9, -3.5, -5, -3.5, 0, -8, 0, 8, -5, 3.5, -9, 3.5 }))
        if muted then
            -- крестик из двух диагоналей толщиной ~2 единицы
            shape(col, poly_path(cx, cy, u, { 2.3, -3.7, 3.7, -5.1, 10.1, 1.3, 8.7, 2.7 }))
            shape(col, poly_path(cx, cy, u, { 8.7, -5.1, 10.1, -3.7, 3.7, 2.7, 2.3, 1.3 }))
        else
            if level > 0 then shape(col, arc_band(cx, cy, u, 3.2, 5.0, -50, 50)) end
            if level > 50 then shape(col, arc_band(cx, cy, u, 7.0, 8.8, -50, 50)) end
        end
    end,
}


---------------------------------------------------------------------------
-- Настройки (сохраняются в cmp-settings.json рядом с mpv.conf)
---------------------------------------------------------------------------

local settings = { lang = "ru", click_pause = true, remaining = false, theme = "system", volume = 80, mute = false }
local settings_path = mp.command_native({ "expand-path", "~~/cmp-settings.json" })

local function load_settings()
    local f = io.open(settings_path, "r")
    if not f then return end
    local data = utils.parse_json(f:read("*a") or "")
    f:close()
    if type(data) ~= "table" then return end
    for k, v in pairs(data) do
        if settings[k] ~= nil and type(v) == type(settings[k]) then settings[k] = v end
    end
end

local function save_settings()
    local json = utils.format_json(settings) -- вторым значением возвращает ошибку, не передаём её в write
    local f = json and io.open(settings_path, "w")
    if not f then return end
    f:write(json)
    f:close()
end

load_settings()
if settings.lang ~= "ru" and settings.lang ~= "en" then settings.lang = "ru" end
if not ({ system = 1, light = 1, dark = 1 })[settings.theme] then settings.theme = "system" end

-- Тема Windows («Режим приложений: тёмный/светлый») приходит от CMP.exe
-- через user-data/cmp/system-dark и обновляется на лету.
local function apply_theme()
    local dark = settings.theme == "dark"
    if settings.theme == "system" then
        dark = mp.get_property_native("user-data/cmp/system-dark") == "yes"
    end
    for k, v in pairs(PALETTES[dark and "dark" or "light"]) do C[k] = v end
    st.dirty = true
end
apply_theme()
mp.observe_property("user-data/cmp/system-dark", "native", apply_theme)

---------------------------------------------------------------------------
-- Тексты интерфейса
---------------------------------------------------------------------------

local T = {
    ru = {
        drop = "Перетащите видео в окно",
        drop2 = "или нажмите Ctrl+O, чтобы открыть файл",
        open = "Открыть файлы…", add = "Добавить в плейлист…",
        audio = "Аудиодорожка", subs = "Субтитры", device = "Аудиоустройство",
        aspect = "Соотношение сторон", speed = "Скорость", fullscreen = "Полный экран",
        settings = "Настройки", language = "Язык",
        theme = "Тема", theme_system = "Как в системе", theme_light = "Светлая", theme_dark = "Тёмная", click_pause = "Пауза кликом мыши (ЛКМ)",
        make_default = "Сделать CMP плеером по умолчанию…",
        add_audio = "Добавить аудиодорожку из файла…", add_sub = "Добавить субтитры из файла…",
        subs_off = "Выключить", no_tracks = "Нет дорожек", no_devices = "Нет устройств",
        system_default = "Системное по умолчанию", auto = "Авто",
        faster = "Быстрее", slower = "Медленнее",
        track = "Дорожка", channels = "кан.", file = "файл",
        speed_osd = "Скорость: ", dub_attached = "Озвучка подключена к видео",
        remaining_on = "Справа: оставшееся время", remaining_off = "Справа: длительность",
        unknown_lang = "неизвестный",
        subs_off_osd = "Субтитры выключены", audio_off_osd = "Без звука", aspect_osd = "Соотношение сторон: ",
    },
    en = {
        drop = "Drop a video here",
        drop2 = "or press Ctrl+O to open a file",
        open = "Open files…", add = "Add to playlist…",
        audio = "Audio track", subs = "Subtitles", device = "Audio device",
        aspect = "Aspect ratio", speed = "Speed", fullscreen = "Fullscreen",
        settings = "Settings", language = "Language",
        theme = "Theme", theme_system = "Use system setting", theme_light = "Light", theme_dark = "Dark", click_pause = "Pause on mouse click (LMB)",
        make_default = "Make CMP the default player…",
        add_audio = "Add audio track from file…", add_sub = "Add subtitles from file…",
        subs_off = "Off", no_tracks = "No tracks", no_devices = "No devices",
        system_default = "System default", auto = "Auto",
        faster = "Faster", slower = "Slower",
        track = "Track", channels = "ch", file = "file",
        speed_osd = "Speed: ", dub_attached = "Audio track attached to the video",
        remaining_on = "Right: time remaining", remaining_off = "Right: duration",
        unknown_lang = "unknown",
        subs_off_osd = "Subtitles off", audio_off_osd = "No audio", aspect_osd = "Aspect ratio: ",
    },
}

local function L(key) return T[settings.lang][key] or T.ru[key] or key end

-- Языки дорожек: код ISO 639 → { по-русски, по-английски }
local LANG_NAMES = {
    rus = { "Русский", "Russian" }, eng = { "Английский", "English" }, jpn = { "Японский", "Japanese" },
    ukr = { "Украинский", "Ukrainian" }, bel = { "Белорусский", "Belarusian" },
    deu = { "Немецкий", "German" }, fra = { "Французский", "French" }, spa = { "Испанский", "Spanish" },
    ita = { "Итальянский", "Italian" }, por = { "Португальский", "Portuguese" },
    zho = { "Китайский", "Chinese" }, kor = { "Корейский", "Korean" }, pol = { "Польский", "Polish" },
    ces = { "Чешский", "Czech" }, tur = { "Турецкий", "Turkish" }, ara = { "Арабский", "Arabic" },
    hin = { "Хинди", "Hindi" }, tha = { "Тайский", "Thai" }, vie = { "Вьетнамский", "Vietnamese" },
    ind = { "Индонезийский", "Indonesian" }, nld = { "Нидерландский", "Dutch" },
    swe = { "Шведский", "Swedish" }, nor = { "Норвежский", "Norwegian" }, fin = { "Финский", "Finnish" },
    dan = { "Датский", "Danish" }, hun = { "Венгерский", "Hungarian" }, ron = { "Румынский", "Romanian" },
    ell = { "Греческий", "Greek" }, heb = { "Иврит", "Hebrew" }, kaz = { "Казахский", "Kazakh" },
    und = { "Неизвестный", "Unknown" },
}
local LANG_ALIAS = {
    ru = "rus", en = "eng", ja = "jpn", jp = "jpn", uk = "ukr", ua = "ukr", be = "bel", de = "deu",
    ger = "deu", fr = "fra", fre = "fra", es = "spa", it = "ita", pt = "por", zh = "zho", chi = "zho",
    ko = "kor", pl = "pol", cs = "ces", cze = "ces", tr = "tur", ar = "ara", hi = "hin", th = "tha",
    vi = "vie", id = "ind", nl = "nld", dut = "nld", sv = "swe", no = "nor", nb = "nor", nob = "nor",
    fi = "fin", da = "dan", hu = "hun", ro = "ron", rum = "ron", el = "ell", gre = "ell", he = "heb",
    kk = "kaz",
}

local function lang_name(code)
    if not code or code == "" then return nil end
    local c = code:lower():match("^(%a+)") or code:lower()
    c = LANG_ALIAS[c] or c
    local names = LANG_NAMES[c]
    if names then return names[settings.lang == "en" and 2 or 1] end
    return code
end

local function publish_lang()
    -- Rust-часть берёт отсюда язык для диалогов и сообщений.
    mp.set_property("user-data/cmp/lang", settings.lang)
end
publish_lang()

---------------------------------------------------------------------------
-- Панель
---------------------------------------------------------------------------

local function prop(name, def)
    local v = mp.get_property_native(name)
    if v == nil then return def end
    return v
end

local BAR_H = 44 -- высота панели в «точках» (умножается на масштаб экрана)

local function bar_height()
    return math.floor(BAR_H * st.scale + 0.5)
end

local function in_rect(e, x, y)
    return x >= e.x and x <= e.x + e.w and y >= e.y and y <= e.y + e.h
end

local function hit(x, y)
    for i = #st.elements, 1, -1 do
        local e = st.elements[i]
        if e.id ~= "bar" and in_rect(e, x, y) then return e end
    end
end

local function over_bar(y)
    return st.visible and y >= st.bar_top
end

local function add_el(id, x, y, w, h, extra)
    local e = extra or {}
    e.id, e.x, e.y, e.w, e.h = id, x, y, w, h
    st.elements[#st.elements + 1] = e
    return e
end

local function el(id)
    for _, e in ipairs(st.elements) do if e.id == id then return e end end
end

-- hit — необязательная увеличенная зона клика {x, y, w, h}, iscale — масштаб значка.
local function button(id, icon, cx, cy, size, hit_rect, iscale, ...)
    local s = st.scale
    local e = hit_rect and add_el(id, hit_rect[1], hit_rect[2], hit_rect[3], hit_rect[4])
        or add_el(id, cx - size / 2, cy - size / 2, size, size)
    local hovered = st.hover and in_rect(e, st.mx, st.my) and not st.dragging
    if hovered then shape(C.hover, rrect_path(cx - size / 2, cy - size / 2, size, size, 6 * s)) end
    ICONS[icon](cx, cy, s * 0.8 * (iscale or 1), hovered and C.accent or C.text, ...)
end

-- Примерная ширина строки из цифр и двоеточий в шрифте Segoe UI.
local function text_w(str, size)
    return #str * size * 0.56
end

local function draw_idle()
    local s = st.scale
    local cy = (st.h - bar_height()) / 2
    text(st.w / 2, cy - 14 * s, 5, 22 * s, "D0D0D0", L("drop"))
    text(st.w / 2, cy + 16 * s, 5, 15 * s, "8A8A8A", L("drop2"))
end

-- Панель в одну строку:
-- [◀◀][▶][▶▶] 01:23 ━━━━━━━●──────── 23:45  [1.5x] 🔊 ━━━●─  [⛶]
-- В узком окне сначала прячутся скорость, ползунок громкости и время, а сама панель
-- не сжимается и не растягивается.
local function draw_bar()
    local s, w, h = st.scale, st.w, st.h
    local H = bar_height()
    local y0 = h - H
    local cy = y0 + H / 2 + 0.5 * s
    st.bar_top = y0

    add_el("bar", 0, y0, w, H)
    shape(C.bar, rect_path(0, y0, w, H))
    shape(C.line, rect_path(0, y0, w, math.max(1, math.floor(s))))

    local idle = prop("idle-active", false)
    local duration = prop("duration", 0) or 0
    local pos = prop("time-pos", 0) or 0
    local long = duration >= 3600
    local many = prop("playlist-count", 0) > 1
    local speed = prop("speed", 1)
    local bs = 32 * s

    -- Левая группа: пред. / пауза / след.
    local x = 6 * s
    if many then
        button("prev", "prev", x + bs / 2, cy, bs); x = x + bs + 2 * s
    end
    local paused = prop("pause", false) or idle or prop("eof-reached", false)
    button("play", paused and "play" or "pause", x + bs / 2, cy, bs, nil, 1.05); x = x + bs + 2 * s
    if many then
        button("next", "next", x + bs / 2, cy, bs); x = x + bs + 2 * s
    end
    -- x — правый край значка последней кнопки (сам значок уже кнопки примерно на 9 pt с каждой стороны)
    x = x - 2 * s - 9 * s

    -- Правая группа: полный экран (зона клика до угла окна), громкость, скорость.
    local fbs = 38 * s
    local fx = w - 4 * s - fbs / 2
    local fs = prop("fullscreen", false)
    button("fs", fs and "windowed" or "fullscreen", fx, cy, fbs,
        { fx - fbs / 2, y0 + 2 * s, w - (fx - fbs / 2), H - 2 * s }, 1.15)
    local right = fx - fbs / 2 - 6 * s

    local tsize = 17 * s
    local tlong = text_w(long and "0:00:00" or "00:00", tsize)
    local tw_right = text_w(long and "-0:00:00" or "-00:00", tsize)
    -- Сколько места нужно полосе перемотки, чтобы ей было удобно пользоваться.
    local min_seek = 120 * s
    local function room(extra) return right - x - extra end

    local vw = 80 * s
    local show_slider = room(vw + 12 * s + bs + tlong + tw_right + 24 * s) >= min_seek
    local show_speed = math.abs(speed - 1) > 1e-3
        and room((show_slider and vw + 12 * s or 0) + bs + tlong + tw_right + 24 * s + 52 * s) >= min_seek
    local show_time = room((show_slider and vw + 12 * s or 0) + bs + tlong + tw_right + 24 * s) >= 60 * s

    local vol = prop("volume", 100)
    local vmax = prop("volume-max", 100)
    local muted = prop("mute", false)
    if show_slider then
        local vx1 = right - 4 * s
        local vx0 = vx1 - vw
        local ve = add_el("vol", vx0 - 6 * s, cy - 11 * s, vw + 12 * s, 22 * s, { x0 = vx0, x1 = vx1, max = vmax })
        local vh = 4 * s
        local frac = muted and 0 or clamp(vol / vmax, 0, 1)
        shape(C.track, rrect_path(vx0, cy - vh / 2, vw, vh, vh / 2))
        if frac > 0 then shape(C.accent, rrect_path(vx0, cy - vh / 2, vw * frac, vh, vh / 2)) end
        local vhover = st.hover and in_rect(ve, st.mx, st.my) or st.dragging == "vol"
        local kr = (vhover and 6 or 4.5) * s
        shape(C.line, circle_path(vx0 + vw * frac, cy, kr + 1 * s))
        if vmax > 100 then
            -- отметка 100%: правее неё звук усиливается и может хрипеть
            local tx = vx0 + vw * 100 / vmax
            shape(C.subtle, rect_path(tx - 0.5 * s, cy - 6 * s, 1 * s, 12 * s))
        end
        shape(C.knob, circle_path(vx0 + vw * frac, cy, kr))
        if vhover then
            local label = math.floor(vol + 0.5) .. "%"
            local lw = text_w(label, 12 * s) + 12 * s
            local lx = clamp(vx0 + vw * frac - lw / 2, 2 * s, w - lw - 2 * s)
            shape(C.tipbg, rrect_path(lx, y0 - 26 * s, lw, 20 * s, 5 * s), "20")
            text(lx + lw / 2, y0 - 16 * s, 5, 12 * s, C.tiptext, label)
        end
        right = vx0 - 6 * s
    end
    button("mute", "volume", right - bs / 2, cy, bs, nil, nil, vol, muted)
    right = right - bs + 9 * s -- right — левый край значка громкости

    if show_speed then
        local sw = 46 * s
        right = right - 6 * s
        local e = add_el("speed", right - sw, cy - 11 * s, sw, 22 * s)
        local hov = st.hover and in_rect(e, st.mx, st.my)
        shape(hov and C.hover or C.pill, rrect_path(e.x, e.y, sw, 22 * s, 11 * s))
        text(e.x + sw / 2, cy, 5, 12.5 * s, hov and C.accent or C.text, fmt_speed(speed))
        right = right - sw
    end

    -- Время и полоса перемотки занимают всё, что осталось посередине.
    local x0, x1 = x, right
    if show_time then
        local left_label = idle and "--:--" or fmt_time(pos, long)
        local right_label
        if idle then
            right_label = "--:--"
        elseif settings.remaining then
            right_label = "-" .. fmt_time(math.max(0, duration - pos), long)
        else
            right_label = fmt_time(duration, long)
        end
        -- Подписи прижаты к полосе: слева — правым краем, справа — левым,
        -- поэтому зазор до полосы с обеих сторон одинаковый.
        -- Каждая подпись стоит по центру своего «гнезда» с одинаковыми отступами:
        -- кнопка | отступ | время | отступ | полоса | отступ | время | отступ | кнопка.
        -- Центрирование делает раскладку симметричной, даже если ширина текста
        -- оценена неточно.
        local gap = 12 * s
        local lw = text_w(left_label, tsize)
        local rw = text_w(right_label, tsize)
        local slot = math.max(lw, rw)
        x0 = x + gap + slot + gap
        x1 = right - gap - slot - gap
        text(x + gap + slot / 2, cy, 5, tsize, C.time, left_label)
        local tre = add_el("tright", x1 + gap - 4 * s, y0, slot + 8 * s, H)
        local thov = st.hover and in_rect(tre, st.mx, st.my)
        text(x1 + gap + slot / 2, cy, 5, tsize, thov and C.accent or C.time, right_label)
    end
    if x1 - x0 < 20 * s then return end

    local seek = add_el("seek", x0 - 6 * s, y0 + 2 * s, (x1 - x0) + 12 * s, H - 4 * s, { x0 = x0, x1 = x1 })
    local seek_hover = st.hover and in_rect(seek, st.mx, st.my) or st.dragging == "seek"
    local th = (seek_hover and 6 or 4) * s
    shape(C.track, rrect_path(x0, cy - th / 2, x1 - x0, th, th / 2))
    if duration > 0 then
        -- Загруженная часть (как на YouTube) имеет смысл только для потоков из сети:
        -- у файла на диске кэш всегда чуть впереди и только отвлекает.
        local cache = prop("demuxer-via-network", false) and (prop("demuxer-cache-time", 0) or 0) or 0
        if cache > pos then
            local cw = (x1 - x0) * clamp(cache / duration, 0, 1)
            shape(C.cache, rrect_path(x0, cy - th / 2, cw, th, th / 2))
        end
        local fw = (x1 - x0) * clamp(pos / duration, 0, 1)
        if fw > 0 then shape(C.accent, rrect_path(x0, cy - th / 2, fw, th, th / 2)) end
        if seek_hover then
            shape(C.line, circle_path(x0 + fw, cy, 7 * s))
            shape(C.knob, circle_path(x0 + fw, cy, 6 * s))
            local hx = clamp(st.mx, x0, x1)
            local label = fmt_time((hx - x0) / (x1 - x0) * duration, long)
            local lw = text_w(label, 12.5 * s) + 14 * s
            local lx = clamp(hx - lw / 2, 2 * s, w - lw - 2 * s)
            shape(C.tipbg, rrect_path(lx, y0 - 28 * s, lw, 22 * s, 5 * s), "20")
            text(lx + lw / 2, y0 - 17 * s, 5, 12.5 * s, C.tiptext, label)
        end
    end
end

local function should_show()
    if not prop("fullscreen", false) then return true end
    if st.dragging or prop("idle-active", false) then return true end
    if st.hover and st.my >= st.h - bar_height() then return true end
    if prop("pause", false) then return true end
    return now() - st.last_move < HIDE_DELAY
end

-- Окно можно таскать мышью за видео, но не за панель: иначе ползунки громкости
-- и перемотки «уезжают» вместе с окном.
local function update_dragging()
    local allow = not st.dragging and not (st.hover and over_bar(st.my))
    if allow ~= st.drag_allowed then
        st.drag_allowed = allow
        mp.set_property_bool("window-dragging", allow)
    end
end

local function update_margin()
    -- В оконном режиме панель не перекрывает видео (как в VLC), в полноэкранном — поверх.
    local m = 0
    if not prop("fullscreen", false) and st.h > 0 then
        m = bar_height() / st.h
    end
    if math.abs(m - st.margin) > 1e-4 then
        st.margin = m
        mp.set_property_number("video-margin-ratio-bottom", m)
    end
end

-- CMP.exe держит пропорции окна, когда его тянут за край (WM_SIZING). Для этого
-- ему нужны пропорции картинки (с учётом выбранного соотношения сторон и поворота)
-- и высота панели в пикселях окна.
local last_geometry = ""
local function publish_geometry()
    local vo = mp.get_property_native("video-out-params")
    local aspect = 0
    if vo and (vo.dw or 0) > 0 and (vo.dh or 0) > 0 then
        local w, h = vo.dw, vo.dh
        if vo.rotate == 90 or vo.rotate == 270 then w, h = h, w end
        aspect = w / h
    end
    local g = string.format("%.5f %d", aspect, bar_height())
    if g ~= last_geometry then
        last_geometry = g
        mp.commandv("script-message", "cmp-geometry", string.format("%.5f", aspect),
            tostring(bar_height()))
    end
end

local function render()
    if st.resizing then return end
    local dim = mp.get_property_native("osd-dimensions")
    if not dim or dim.w == 0 or dim.h == 0 then return end
    st.w, st.h = dim.w, dim.h
    st.scale = clamp(prop("display-hidpi-scale", 1) or 1, 1, 3)

    update_margin()
    out = {}
    st.elements = {}
    st.visible = should_show()
    if prop("idle-active", false) then draw_idle() end
    if st.visible then
        draw_bar()
    else
        st.bar_top = 1e9
    end
    update_dragging()
    publish_geometry()
    -- res_x = 0: mpv сам считает ширину из высоты и пропорций окна. Пока окно
    -- меняет размер, панель в худшем случае чуть масштабируется, но не растягивается.
    overlay.res_x, overlay.res_y = 0, st.h
    overlay.data = table.concat(out, "\n")
    overlay:update()
    st.dirty = false
end

local function mark() st.dirty = true end

mp.add_periodic_timer(0.05, function()
    -- Автоскрытие в полноэкранном режиме тоже проверяется здесь.
    if st.dirty or st.visible ~= should_show() then render() end
end)

for _, p in ipairs({ "time-pos", "duration", "pause", "idle-active", "eof-reached", "volume", "mute",
    "fullscreen", "playlist-count", "playlist-pos", "speed", "display-hidpi-scale",
    "demuxer-cache-time", "volume-max", "video-out-params" }) do
    mp.observe_property(p, "native", mark)
end
-- Пока окно тянут за край, mpv успевает показать кадры нового размера со
-- старой панелью (особенно заметно при масштабе Windows 125-150%), и панель
-- дёргается. Поэтому на время изменения размера панель прячется. Начало и конец
-- перетаскивания края сообщает CMP.exe (user-data/cmp/sizing, из оконной процедуры
-- Windows); для остальных случаев (развернуть, Aero Snap, Linux) — пауза в
-- RESIZE_SETTLE секунд после последнего изменения размера.
local RESIZE_SETTLE = 0.15
local last_dim_w, last_dim_h = 0, 0
local settle_timer = nil
local win_sizing = false

local function hide_panel()
    st.resizing = true
    overlay.data = ""
    overlay:update()
end

local function show_panel()
    if win_sizing or settle_timer then return end
    st.resizing = false
    render()
end

local function settle(delay)
    if settle_timer then settle_timer:kill() end
    settle_timer = mp.add_timeout(delay, function()
        settle_timer = nil
        show_panel()
    end)
end

mp.observe_property("osd-dimensions", "native", function(_, dim)
    local w, h = dim and dim.w or 0, dim and dim.h or 0
    local changed = last_dim_w > 0 and (w ~= last_dim_w or h ~= last_dim_h)
    last_dim_w, last_dim_h = w, h
    if not changed then
        show_panel()
        return
    end
    hide_panel()
    -- Отступ под панель пересчитывается сразу, даже пока она спрятана: иначе старое
    -- соотношение на новой высоте сплющивает или растягивает видео.
    -- Но пока край окна тянут мышью (win_sizing), отступ не трогаем: каждое его
    -- изменение заново раскладывает видео, и картинка «дрожит, как желе».
    -- Со старым соотношением полоса снизу просто плавно растёт/сжимается вместе
    -- с окном, а точный отступ ставится, когда кнопку отпустят.
    if h > 0 and not win_sizing then
        st.w, st.h = w, h
        update_margin()
    end
    if not win_sizing then settle(RESIZE_SETTLE) end
end)

mp.observe_property("user-data/cmp/sizing", "native", function(_, v)
    local on = (v == "yes" or v == true)
    if on == win_sizing then return end
    win_sizing = on
    if on then hide_panel() else settle(0.05) end
end)

-- При входе/выходе из полного экрана панель на мгновение рисовалась в старом
-- масштабе (огромной). Поэтому прячем её до того, как окно получит новый размер.
local function hide_until_resize()
    hide_panel()
    settle(0.4)
end

local function toggle_fullscreen(value)
    hide_until_resize()
    if value == nil then
        mp.command("cycle fullscreen")
    else
        mp.set_property_bool("fullscreen", value)
    end
end

local fs_seen = false
mp.observe_property("fullscreen", "native", function()
    -- первый вызов приходит сразу при подписке, это не смена режима
    if fs_seen and not settle_timer then hide_until_resize() end
    fs_seen = true
end)

---------------------------------------------------------------------------
-- Мышь
---------------------------------------------------------------------------

-- Перемотка перетаскиванием, как в VLC: каждый сдвиг курсора — точная перемотка
-- на этот кадр, видео продолжает идти; отпускание кнопки ничего не перезапускает.
-- mpv сам отбрасывает устаревшие запросы, пока предыдущая перемотка не закончилась.
local function seek_to(x)
    local e = el("seek")
    if not e or (prop("duration", 0) or 0) <= 0 then return end
    local pct = clamp((x - e.x0) / (e.x1 - e.x0), 0, 1) * 100
    if st.last_seek_pct and math.abs(pct - st.last_seek_pct) < 1e-3 then return end
    st.last_seek_pct = pct
    mp.commandv("seek", tostring(pct), "absolute-percent+exact")
end

local function vol_to(x)
    local e = el("vol")
    if not e then return end
    local v = clamp((x - e.x0) / (e.x1 - e.x0), 0, 1) * e.max
    mp.set_property_number("volume", math.floor(v + 0.5))
    if prop("mute", false) then mp.set_property_bool("mute", false) end
end

local function toggle_play()
    if prop("idle-active", false) then
        mp.commandv("script-message", "cmp-open")
    elseif prop("eof-reached", false) then
        mp.commandv("seek", "0", "absolute")
        mp.set_property_bool("pause", false)
    else
        mp.command("cycle pause")
    end
end

local function toggle_remaining()
    settings.remaining = not settings.remaining
    save_settings()
    mp.osd_message(settings.remaining and L("remaining_on") or L("remaining_off"), 1.5)
    mark()
end

local ACTIONS = {
    play = toggle_play,
    prev = function() mp.command("playlist-prev") end,
    next = function() mp.command("playlist-next") end,
    fs = function() toggle_fullscreen() end,
    mute = function() mp.command("cycle mute") end,
    speed = function() mp.set_property_number("speed", 1) end,
}

mp.observe_property("mouse-pos", "native", function(_, m)
    if not m then return end
    local moved = m.x ~= st.mx or m.y ~= st.my
    st.mx, st.my, st.hover = m.x, m.y, m.hover
    if moved then st.last_move = now() end
    if st.dragging == "seek" then seek_to(st.mx) end
    if st.dragging == "vol" then vol_to(st.mx) end
    update_dragging()
    mark()
end)

-- Позицию курсора в момент клика читаем напрямую: событие кнопки может прийти
-- раньше, чем обновится наблюдаемое свойство mouse-pos.
local function sync_mouse()
    local m = mp.get_property_native("mouse-pos")
    if m then st.mx, st.my, st.hover = m.x, m.y, m.hover end
end

mp.add_forced_key_binding("MBTN_LEFT", "cmp-click", function(t)
    sync_mouse()
    if t.event == "down" then
        if over_bar(st.my) then
            local e = hit(st.mx, st.my)
            if e and e.id == "seek" then
                st.dragging = "seek"; st.last_seek_pct = nil; seek_to(st.mx)
            elseif e and e.id == "vol" then
                st.dragging = "vol"; vol_to(st.mx)
            else
                st.pressed = e and e.id or nil
            end
        else
            st.down_outside = true
        end
        mark()
    elseif t.event == "up" then
        if st.dragging == "seek" then
            -- ничего: видео уже идёт с того места, где отпустили
        elseif st.pressed then
            local e = hit(st.mx, st.my)
            if e and e.id == st.pressed and ACTIONS[e.id] then ACTIONS[e.id]() end
        elseif st.down_outside then
            if now() - st.dbl_time < 0.5 then
                -- второй клик двойного щелчка уже обработан как «полный экран»
            elseif prop("idle-active", false) then
                mp.commandv("script-message", "cmp-open")
            elseif settings.click_pause then
                -- Пауза по клику — с небольшой задержкой, чтобы двойной клик
                -- (полный экран) не ставил видео на паузу.
                if st.click_timer then st.click_timer:kill() end
                st.click_timer = mp.add_timeout(DBL_CLICK, function()
                    st.click_timer = nil
                    toggle_play()
                end)
            end
        end
        st.dragging, st.pressed, st.down_outside = nil, nil, false
        mark()
    end
end, { complex = true })

mp.add_key_binding("MBTN_LEFT_DBL", "dblclick", function()
    sync_mouse()
    if over_bar(st.my) or prop("idle-active", false) then return end
    if st.click_timer then st.click_timer:kill(); st.click_timer = nil end
    st.dbl_time = now()
    toggle_fullscreen()
end)

---------------------------------------------------------------------------
-- Скорость
---------------------------------------------------------------------------

local function set_speed(v)
    mp.set_property_number("speed", v)
    mp.osd_message(L("speed_osd") .. fmt_speed(v))
end

mp.add_key_binding("]", "speed-up", function()
    local cur = prop("speed", 1)
    for _, v in ipairs(SPEEDS) do
        if v > cur + 1e-6 then return set_speed(v) end
    end
    set_speed(SPEEDS[#SPEEDS])
end, { repeatable = true })

mp.add_key_binding("[", "speed-down", function()
    local cur = prop("speed", 1)
    for i = #SPEEDS, 1, -1 do
        if SPEEDS[i] < cur - 1e-6 then return set_speed(SPEEDS[i]) end
    end
    set_speed(SPEEDS[1])
end, { repeatable = true })

mp.add_key_binding("BS", "speed-reset", function() set_speed(1) end)
mp.register_script_message("set-speed", function(v) set_speed(tonumber(v) or 1) end)

---------------------------------------------------------------------------
-- Меню по правому клику
---------------------------------------------------------------------------

local function q(s)
    return '"' .. tostring(s):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

-- Папка и имя внешнего файла дорожки. Озвучки разных студий часто лежат в папках
-- «Rus Sound», «Ukr Sound» под одинаковыми именами, поэтому папку тоже показываем,
-- если она не та же, что у видео.
local function ext_parts(t)
    local f = t["external-filename"]
    if not f then return nil end
    f = f:gsub("\\", "/")
    local dir, name = f:match("^(.*)/([^/]+)$")
    if not dir then return nil, f end
    local video_dir = (mp.get_property("path") or ""):gsub("\\", "/"):match("^(.*)/[^/]+$")
    if video_dir and dir:lower() == video_dir:lower() then return nil, name end
    return dir:match("([^/]+)$"), name
end

local function ext_file_label(t)
    local folder, name = ext_parts(t)
    if not name then return nil end
    return folder and (folder .. "\\" .. name) or name
end

local function track_title(t)
    local parts = {}
    local file = ext_file_label(t)
    local lname = lang_name(t.lang)
    if lname then parts[#parts + 1] = lname end
    if t.title and t.title ~= "" and t.title ~= file then parts[#parts + 1] = t.title end
    if t.codec then parts[#parts + 1] = t.codec end
    if t["demux-channel-count"] then parts[#parts + 1] = t["demux-channel-count"] .. " " .. L("channels") end
    if file then parts[#parts + 1] = L("file") .. ": " .. file end
    local s = table.concat(parts, " · ")
    return t.id .. ". " .. (s ~= "" and s or L("track"))
end

local function checked(c) return c and { "checked" } or {} end

local function tracks_menu(kind, off_title, add_title, add_msg)
    local items = {}
    local any = false
    local prop_name = kind == "sub" and "sid" or "aid"
    if off_title then
        local cur = prop(prop_name, "no")
        items[#items + 1] = { title = off_title, cmd = "set " .. prop_name .. " no",
            state = checked(cur == false or cur == "no") }
    end
    for _, t in ipairs(prop("track-list", {})) do
        if t.type == kind then
            any = true
            items[#items + 1] = { title = track_title(t), cmd = "set " .. prop_name .. " " .. t.id,
                state = checked(t.selected) }
        end
    end
    if not any then
        items[#items + 1] = { title = L("no_tracks"), state = { "disabled" } }
    end
    items[#items + 1] = { type = "separator" }
    items[#items + 1] = { title = add_title, cmd = "script-message " .. add_msg }
    return items
end

local function devices_menu()
    local items = {}
    local cur = prop("audio-device", "auto")
    for _, d in ipairs(prop("audio-device-list", {})) do
        local title = d.description or d.name
        if d.name == "auto" then title = L("system_default") end
        items[#items + 1] = { title = title, cmd = "set audio-device " .. q(d.name), state = checked(d.name == cur) }
    end
    if #items == 0 then items[1] = { title = L("no_devices"), state = { "disabled" } } end
    return items
end

local ASPECTS = {
    { nil, "-1" }, { "16:9", "16:9" }, { "4:3", "4:3" }, { "21:9", "2.333" }, { "16:10", "16:10" },
    { "2.35:1", "2.35" }, { "1.85:1", "1.85" }, { "5:4", "5:4" }, { "1:1", "1:1" },
}

local function aspect_value(s)
    local a, b = s:match("^([%d%.]+):([%d%.]+)$")
    if a then return tonumber(a) / tonumber(b) end
    return tonumber(s)
end

local function aspect_menu()
    local cur = tonumber(mp.get_property("video-aspect-override")) or -1
    local items = {}
    for _, a in ipairs(ASPECTS) do
        local v = aspect_value(a[2])
        local is_cur = (v < 0 and cur < 0) or (v > 0 and math.abs(v - cur) < 0.01)
        items[#items + 1] = { title = a[1] or L("auto"), cmd = "set video-aspect-override " .. a[2],
            state = checked(is_cur) }
    end
    return items
end

local function speed_menu()
    local cur = prop("speed", 1)
    local items = {}
    for _, v in ipairs({ 0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5 }) do
        items[#items + 1] = { title = fmt_speed(v), cmd = "script-message-to cmp_ui set-speed " .. v,
            state = checked(math.abs(cur - v) < 1e-3) }
    end
    items[#items + 1] = { type = "separator" }
    items[#items + 1] = { title = L("faster"), cmd = "script-binding cmp_ui/speed-up", shortcut = "]" }
    items[#items + 1] = { title = L("slower"), cmd = "script-binding cmp_ui/speed-down", shortcut = "[" }
    return items
end

mp.register_script_message("set-lang", function(lang)
    if T[lang] then
        settings.lang = lang
        save_settings()
        publish_lang()
        mark()
    end
end)

mp.register_script_message("set-theme", function(theme)
    if ({ system = 1, light = 1, dark = 1 })[theme] then
        settings.theme = theme
        save_settings()
        apply_theme()
    end
end)

mp.register_script_message("toggle-click-pause", function()
    settings.click_pause = not settings.click_pause
    save_settings()
end)

local function settings_menu()
    return {
        { title = L("language"), type = "submenu", submenu = {
            { title = "Русский", cmd = "script-message-to cmp_ui set-lang ru", state = checked(settings.lang == "ru") },
            { title = "English", cmd = "script-message-to cmp_ui set-lang en", state = checked(settings.lang == "en") },
        } },
        { title = L("theme"), type = "submenu", submenu = {
            { title = L("theme_system"), cmd = "script-message-to cmp_ui set-theme system",
                state = checked(settings.theme == "system") },
            { title = L("theme_light"), cmd = "script-message-to cmp_ui set-theme light",
                state = checked(settings.theme == "light") },
            { title = L("theme_dark"), cmd = "script-message-to cmp_ui set-theme dark",
                state = checked(settings.theme == "dark") },
        } },
        { title = L("click_pause"), cmd = "script-message-to cmp_ui toggle-click-pause",
            state = checked(settings.click_pause) },
        { type = "separator" },
        { title = L("make_default"), cmd = "script-message cmp-register" },
    }
end

local function build_menu()
    local has_file = not prop("idle-active", false)
    local function sub(title, items, enabled)
        return { title = title, type = "submenu", submenu = items, state = enabled == false and { "disabled" } or {} }
    end
    return {
        { title = L("open"), cmd = "script-message cmp-open", shortcut = "Ctrl+O" },
        { title = L("add"), cmd = "script-message cmp-add", shortcut = "Ctrl+Shift+O" },
        { type = "separator" },
        sub(L("audio"), tracks_menu("audio", nil, L("add_audio"), "cmp-add-audio"), has_file),
        sub(L("subs"), tracks_menu("sub", L("subs_off"), L("add_sub"), "cmp-add-sub"), has_file),
        sub(L("device"), devices_menu()),
        sub(L("aspect"), aspect_menu(), has_file),
        sub(L("speed"), speed_menu(), has_file),
        { type = "separator" },
        { title = L("fullscreen"), cmd = "cycle fullscreen", shortcut = "F", state = checked(prop("fullscreen", false)) },
        { type = "separator" },
        sub(L("settings"), settings_menu()),
    }
end

local function open_menu()
    mp.set_property_native("menu-data", build_menu())
    if mp.get_property("platform") == "windows" and not prop("load-context-menu", false) then
        mp.command("context-menu") -- нативное меню Windows
    else
        mp.commandv("script-message-to", "context_menu", "open")
    end
end

mp.add_key_binding("MENU", "menu", open_menu)

mp.add_forced_key_binding("MBTN_RIGHT", "cmp-rclick", function(t)
    -- В Windows нативное меню открывают по отпусканию кнопки, как в Проводнике.
    local on = mp.get_property("platform") == "windows" and "up" or "down"
    if t.event ~= on then return end
    sync_mouse()
    local e = over_bar(st.my) and hit(st.mx, st.my)
    if e and e.id == "tright" then
        toggle_remaining() -- ПКМ по времени справа: длительность ↔ оставшееся время
    else
        open_menu()
    end
end, { complex = true })

---------------------------------------------------------------------------
-- Отдельная озвучка: видео + аудиофайл, открытые вместе
---------------------------------------------------------------------------
-- Если в плейлисте оказались и видео, и аудиофайлы (выбрали вместе в «Открыть файлы…»,
-- перетащили вместе или передали через «Открыть с помощью»), аудио убирается из плейлиста
-- и подключается к видео как дорожка. Тогда mpv демультиплексирует оба файла вместе:
-- перемотка, пауза и скорость действуют на обе дорожки, рассинхрона нет.

local attached = {} -- norm(путь видео) -> { пути аудио }

local function attach_now()
    local path = mp.get_property("path")
    local list = path and attached[norm(path)]
    if not list then return end
    local existing = {}
    for _, t in ipairs(prop("track-list", {})) do
        if t.type == "audio" and t["external-filename"] then existing[norm(t["external-filename"])] = t.id end
    end
    for i, f in ipairs(list) do
        local id = existing[norm(f)]
        if id then
            if i == 1 then mp.set_property_number("aid", id) end
        else
            mp.commandv("audio-add", f, i == 1 and "select" or "auto")
        end
    end
end

local function match_video(audio, videos)
    local a = stem(audio)
    local best, best_len = nil, 0
    for _, v in ipairs(videos) do
        local s = stem(v.filename)
        if (a:sub(1, #s) == s or s:sub(1, #a) == a) and #s > best_len then
            best, best_len = v, #s
        end
    end
    return best
end

-- Пары «видео → озвучка»: сначала по совпадению имён, затем (если имена совсем разные)
-- одно видео получает все аудио, а N видео и N аудио сопоставляются по порядку имён.
local function pair_audio(videos, audios)
    local pairs_, matched = {}, 0
    for i, a in ipairs(audios) do
        pairs_[i] = match_video(a.filename, videos)
        if pairs_[i] then matched = matched + 1 end
    end
    if matched == 0 then
        if #videos == 1 then
            for i = 1, #audios do pairs_[i] = videos[1] end
        elseif #videos == #audios then
            local vs, order = {}, {}
            for i, v in ipairs(videos) do vs[i] = v end
            for i = 1, #audios do order[i] = i end
            table.sort(vs, function(x, y) return x.filename:lower() < y.filename:lower() end)
            table.sort(order, function(x, y) return audios[x].filename:lower() < audios[y].filename:lower() end)
            for k, i in ipairs(order) do pairs_[i] = vs[k] end
        end
    end
    return pairs_
end

local function process_playlist()
    local pl = mp.get_property_native("playlist") or {}
    if #pl < 2 then return end
    local videos, audios = {}, {}
    for i, e in ipairs(pl) do
        e.index = i - 1
        local x = ext_of(e.filename)
        if VIDEO_EXT[x] then videos[#videos + 1] = e
        elseif AUDIO_EXT[x] then audios[#audios + 1] = e end
    end
    if #videos == 0 or #audios == 0 then return end

    local removed, jump_to = {}, nil
    local cur = prop("playlist-pos", -1)
    local current_path = norm(mp.get_property("path"))
    local touched_current = false
    local pairs_ = pair_audio(videos, audios)
    for i, a in ipairs(audios) do
        local v = pairs_[i]
        if v then
            local key = norm(v.filename)
            attached[key] = attached[key] or {}
            local dup = false
            for _, f in ipairs(attached[key]) do dup = dup or norm(f) == norm(a.filename) end
            if not dup then table.insert(attached[key], a.filename) end
            removed[#removed + 1] = a.index
            if a.index == cur then jump_to = v.filename end
            if key == current_path then touched_current = true end
        end
    end
    if #removed == 0 then return end
    table.sort(removed, function(x, y) return x > y end)
    for _, idx in ipairs(removed) do mp.commandv("playlist-remove", tostring(idx)) end

    if jump_to then
        for i, e in ipairs(mp.get_property_native("playlist") or {}) do
            if e.filename == jump_to then mp.commandv("playlist-play-index", tostring(i - 1)) end
        end
    elseif touched_current and not prop("idle-active", false) then
        attach_now()
    end
    mp.osd_message(L("dub_attached"), 2)
end

mp.observe_property("playlist", "none", function() process_playlist() end)
mp.register_event("file-loaded", attach_now)

---------------------------------------------------------------------------
-- Громкость общая для всех видео (не запоминается для каждого файла отдельно)
---------------------------------------------------------------------------

mp.set_property_number("volume", clamp(settings.volume, 0, prop("volume-max", 200)))
mp.set_property_bool("mute", settings.mute)
local vol_save_timer
local loading = false -- между start-file и file-loaded громкость может вернуть watch_later
mp.register_event("start-file", function() loading = true end)
local function remember_volume()
    if loading then return end
    local v, m = prop("volume", settings.volume), prop("mute", false)
    if v == settings.volume and m == settings.mute then return end
    settings.volume, settings.mute = v, m
    -- сохраняем с задержкой, чтобы не писать файл на каждый шаг колёсика
    if vol_save_timer then vol_save_timer:kill() end
    vol_save_timer = mp.add_timeout(1, save_settings)
end
mp.observe_property("volume", "native", remember_volume)
mp.observe_property("mute", "native", remember_volume)
-- Если старый файл позиции (watch_later) вернул свою громкость, ставим общую обратно.
mp.register_event("file-loaded", function()
    mp.set_property_number("volume", settings.volume)
    mp.set_property_bool("mute", settings.mute)
    loading = false
end)

---------------------------------------------------------------------------
-- Память дорожек: для каждого видео запоминаются подключённые из файлов озвучки
-- и субтитры (только пути, сам видеофайл не меняется) и выбранные дорожки.
-- При повторном открытии всё подключается и выбирается снова; файлы, которых
-- уже нет на месте, молча пропускаются. Позицию запоминает mpv (watch_later).
---------------------------------------------------------------------------

local media_path = mp.command_native({ "expand-path", "~~/cmp-media.json" })
local MEDIA_MAX = 1000 -- столько видео помним, самые давние забываются

local media = {}
do
    local f = io.open(media_path, "r")
    if f then
        local data = utils.parse_json(f:read("*a") or "")
        f:close()
        if type(data) == "table" then media = data end
    end
end

local function abs_path(p)
    if not p or p == "" then return nil end
    if p:match("^%a:[/\\]") or p:match("^[/\\]") or p:match("^%a[%w+.-]+://") then return p end
    return utils.join_path(mp.get_property("working-directory") or "", p)
end

-- Один и тот же файл mpv может отдать в разном виде (слэши, регистр, «\\/» после
-- автоподгрузки из подпапки), поэтому файлы сравниваются по «папка/имя».
local function file_id(p)
    if not p then return nil end
    local s = p:gsub("\\", "/"):gsub("/+", "/"):gsub("/%./", "/"):lower()
    local dir, name = s:match("^(.*)/([^/]+)$")
    if not dir then return s end
    return (dir:match("([^/]+)$") or "") .. "/" .. name
end

local function media_key()
    local p = mp.get_property("path")
    if not p or p:match("^%a[%w+.-]+://") then return nil end -- потоки из сети не запоминаем
    return norm(abs_path(p))
end

local function write_media()
    local keys = {}
    for k, e in pairs(media) do
        if type(e) == "table" then keys[#keys + 1] = k else media[k] = nil end
    end
    if #keys > MEDIA_MAX then
        table.sort(keys, function(a, b) return (media[a].t or 0) > (media[b].t or 0) end)
        for i = MEDIA_MAX + 1, #keys do media[keys[i]] = nil end
    end
    local json = utils.format_json(media)
    local f = json and io.open(media_path, "w")
    if not f then return end
    f:write(json)
    f:close()
end

-- Снимок дорожек текущего видео.
local function media_snapshot()
    local e = { t = os.time(), audio = {}, sub = {} }
    local seen = {}
    local count = { audio = 0, sub = 0 }
    for _, t in ipairs(prop("track-list", {})) do
        if count[t.type] then count[t.type] = count[t.type] + 1 end
        local f = t.external and abs_path(t["external-filename"])
        if f and e[t.type] and not seen[file_id(f)] then
            seen[file_id(f)] = true
            table.insert(e[t.type], f)
        end
    end
    for _, kind in ipairs({ "audio", "sub" }) do
        local t = mp.get_property_native("current-tracks/" .. kind)
        local sel
        if t then
            sel = t.external and { file = abs_path(t["external-filename"]) } or { id = t.id }
        elseif count[kind] > 0 then
            sel = "no"
        end
        e[kind == "audio" and "aid" or "sid"] = sel
    end
    return e
end

local media_cur = nil      -- ключ текущего видео (nil, пока файл грузится)
local media_pending = nil  -- снимок, который ещё не записан
local media_timer = nil
local media_restoring = false

-- Перед записью файл перечитывается: если открыто несколько окон CMP, каждое
-- дописывает только своё видео и не затирает то, что сохранили другие.
local function reload_media()
    local f = io.open(media_path, "r")
    if not f then return end
    local data = utils.parse_json(f:read("*a") or "")
    f:close()
    if type(data) == "table" then media = data end
end

local function media_flush()
    if media_timer then media_timer:kill(); media_timer = nil end
    if media_pending then
        reload_media()
        media[media_pending.key] = media_pending.entry
        media_pending = nil
        write_media()
    end
end

local function media_changed()
    if not media_cur or media_restoring then return end
    -- снимок сразу (после закрытия файла дорожек уже не будет), запись с задержкой
    media_pending = { key = media_cur, entry = media_snapshot() }
    if media_timer then media_timer:kill() end
    media_timer = mp.add_timeout(1, media_flush)
end

local function find_track(kind, sel)
    for _, t in ipairs(prop("track-list", {})) do
        if t.type == kind then
            if sel.file and t.external and file_id(t["external-filename"]) == file_id(sel.file) then return t.id end
            if sel.id and not sel.file and not t.external and t.id == sel.id then return t.id end
        end
    end
end

local function media_restore()
    reload_media() -- другое окно CMP могло сохранить это видео уже после нашего запуска
    media_cur = media_key()
    local e = media_cur and media[media_cur]
    if type(e) ~= "table" then
        media_changed()
        return
    end
    media_restoring = true
    local have = {}
    for _, t in ipairs(prop("track-list", {})) do
        local f = t.external and abs_path(t["external-filename"])
        if f then have[file_id(f)] = true end
    end
    for kind, add in pairs({ audio = "audio-add", sub = "sub-add" }) do
        for _, f in ipairs(type(e[kind]) == "table" and e[kind] or {}) do
            if type(f) == "string" and not have[file_id(f)] and utils.file_info(f) then
                mp.commandv(add, f, "auto")
                have[file_id(f)] = true
            end
        end
    end
    for kind, p in pairs({ audio = "aid", sub = "sid" }) do
        local sel = e[p]
        if sel == "no" then
            mp.set_property(p, "no")
        elseif type(sel) == "table" then
            local id = find_track(kind, sel)
            if id then mp.set_property_number(p, id) end
        end
    end
    media_restoring = false
    media_changed()
end

-- «Добавить аудиодорожку/субтитры из файла…» (диалог в CMP.exe): если этот файл
-- уже подключён (например, mpv сам подхватил его из папки «Rus Sound»), второй раз
-- его не добавляем, а просто выбираем.
mp.register_script_message("add-ext", function(kind, f, flag)
    if kind ~= "audio" and kind ~= "sub" or not f then return end
    local p = kind == "audio" and "aid" or "sid"
    local id = find_track(kind, { file = f })
    if id then
        if flag == "select" then mp.set_property_number(p, id) end
    else
        mp.commandv(kind == "audio" and "audio-add" or "sub-add", f, flag or "auto")
    end
end)

mp.register_event("start-file", function()
    media_flush()
    media_cur = nil
end)
mp.register_event("file-loaded", media_restore)
mp.register_event("end-file", media_flush)
mp.register_event("shutdown", media_flush)
mp.observe_property("track-list", "none", media_changed)
mp.observe_property("current-tracks/audio", "none", media_changed)
mp.observe_property("current-tracks/sub", "none", media_changed)

---------------------------------------------------------------------------
-- Горячие клавиши
---------------------------------------------------------------------------
-- Заданы здесь, а не в input.conf, чтобы работали сразу и после обновлений.
-- input.conf пользователя имеет приоритет: там можно переназначить что угодно.
-- Буквенные клавиши продублированы для русской и украинской раскладки
-- (mpv получает от Windows символ, а не физическую клавишу).

local function cmd(c) return function() mp.command(c) end end

-- Перемотка стрелками с подсказкой «01:45 / 02:00».
local function seek_by(sec, flags)
    return function()
        local dur = prop("duration", 0) or 0
        local pos = prop("time-pos", 0) or 0
        mp.commandv("no-osd", "seek", tostring(sec), flags or "relative")
        if dur > 0 then
            local target = clamp(pos + sec, 0, dur)
            local long = dur >= 3600
            mp.osd_message(fmt_time(target, long) .. " / " .. fmt_time(dur, long), 1.2)
        end
    end
end

-- Смена дорожки с короткой подписью: «Signs & Songs@EMBER (Английский)».
local function cycle_track(kind)
    return function()
        local p = kind == "sub" and "sid" or "aid"
        mp.command("no-osd cycle " .. p)
        local id = prop(p, false)
        local label
        if not id or id == "no" then
            label = kind == "sub" and L("subs_off_osd") or L("audio_off_osd")
        else
            for _, t in ipairs(prop("track-list", {})) do
                if t.type == kind and t.id == id then
                    local folder, file = ext_parts(t)
                    local title = (t.title and t.title ~= "") and t.title or folder or file
                    local lname = lang_name(t.lang)
                    if title and lname then label = title .. " (" .. lname .. ")"
                    else label = title or lname or (L("track") .. " " .. t.id) end
                end
            end
        end
        if label then mp.osd_message(label, 2) end
    end
end

local function cycle_aspect()
    local cur = tonumber(mp.get_property("video-aspect-override")) or -1
    local idx = 1
    for i, a in ipairs(ASPECTS) do
        local v = aspect_value(a[2])
        if (v < 0 and cur < 0) or (v > 0 and math.abs(v - cur) < 0.01) then idx = i end
    end
    local nxt = ASPECTS[idx % #ASPECTS + 1]
    mp.set_property("video-aspect-override", nxt[2])
    mp.osd_message(L("aspect_osd") .. (nxt[1] or L("auto")), 1.5)
end

local KEYS = {
    { { "SPACE", "PLAYPAUSE" }, toggle_play },
    { { "f", "а", "ENTER", "KP_ENTER" }, function() toggle_fullscreen() end },
    { { "ESC" }, function() if prop("fullscreen", false) then toggle_fullscreen(false) end end },
    { { "RIGHT" }, seek_by(5), true },
    { { "LEFT" }, seek_by(-5), true },
    { { "Shift+RIGHT" }, seek_by(1, "relative+exact"), true },
    { { "Shift+LEFT" }, seek_by(-1, "relative+exact"), true },
    { { "Ctrl+RIGHT" }, seek_by(30), true },
    { { "Ctrl+LEFT" }, seek_by(-30), true },
    { { ".", "ю" }, cmd("frame-step"), true },
    { { ",", "б" }, cmd("frame-back-step"), true },
    { { "UP", "WHEEL_UP" }, cmd("add volume 5"), true },
    { { "DOWN", "WHEEL_DOWN" }, cmd("add volume -5"), true },
    { { "m", "ь" }, cmd("cycle mute") },
    { { "ъ", "ї" }, function() mp.command("script-binding cmp_ui/speed-up") end, true },
    { { "х" }, function() mp.command("script-binding cmp_ui/speed-down") end, true },
    { { "PGDWN", "n", "т" }, cmd("playlist-next") },
    { { "PGUP", "p", "з" }, cmd("playlist-prev") },
    { { "v", "м", "a", "ф" }, cycle_track("audio") },
    { { "s", "ы", "і" }, cycle_track("sub") },
    { { "c", "с" }, cycle_aspect },
    { { "S", "Ы", "І" }, cmd("screenshot") },
    { { "i", "ш" }, cmd("script-binding stats/display-stats-toggle") },
    { { "q", "й" }, cmd("quit-watch-later") },
    { { "Ctrl+o", "Ctrl+щ" }, cmd("script-message cmp-open") },
    { { "Ctrl+O", "Ctrl+Shift+o", "Ctrl+Щ", "Ctrl+Shift+щ" }, cmd("script-message cmp-add") },
    { { "Ctrl+v", "Ctrl+м" }, cmd('loadfile "${clipboard/text}"') },
    { { "Shift+F10" }, open_menu },
}

for i, k in ipairs(KEYS) do
    for j, key in ipairs(k[1]) do
        mp.add_key_binding(key, "key-" .. i .. "-" .. j, k[2], { repeatable = k[3] or false })
    end
end

render()
