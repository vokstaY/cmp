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

local C = {
    bar     = "ECECEC", -- фон панели
    line    = "CDCDCD", -- линия над панелью
    text    = "2E2E2E",
    time    = "000000", -- время слева и справа от полосы
    subtle  = "6A6A6A",
    track   = "C8C8C8", -- пустая часть полосы
    cache   = "A9A9A9", -- уже загруженная часть
    accent  = "2B79F0",
    hover   = "DCDCDC", -- подсветка кнопки под курсором
    knob    = "FFFFFF",
    tipbg   = "2E2E2E",
    tiptext = "FFFFFF",
}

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
-- Панель
---------------------------------------------------------------------------

local function prop(name, def)
    local v = mp.get_property_native(name)
    if v == nil then return def end
    return v
end

local function bar_height()
    return math.floor(64 * st.scale)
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

-- hit — необязательная увеличенная зона клика {x, y, w, h}, iscale — масштаб значка.
local function button(id, icon, cx, cy, size, hit, iscale, ...)
    local s = st.scale
    local e = hit and add_el(id, hit[1], hit[2], hit[3], hit[4])
        or add_el(id, cx - size / 2, cy - size / 2, size, size)
    local hovered = st.hover and in_rect(e, st.mx, st.my) and not st.dragging
    if hovered then shape(C.hover, rrect_path(cx - size / 2, cy - size / 2, size, size, 6 * s)) end
    ICONS[icon](cx, cy, s * 0.95 * (iscale or 1), hovered and C.accent or C.text, ...)
end

local function draw_idle()
    local s = st.scale
    text(st.w / 2, (st.h - bar_height()) / 2 - 14 * s, 5, 22 * s, "D0D0D0",
        "Перетащите видео в окно")
    text(st.w / 2, (st.h - bar_height()) / 2 + 16 * s, 5, 15 * s, "8A8A8A",
        "или нажмите Ctrl+O, чтобы открыть файл")
end

local function draw_bar()
    local s, w, h = st.scale, st.w, st.h
    local H = bar_height()
    local y0 = h - H
    st.bar_top = y0

    add_el("bar", 0, y0, w, H)
    shape(C.bar, rect_path(0, y0, w, H))
    shape(C.line, rect_path(0, y0, w, math.max(1, s)))

    local idle = prop("idle-active", false)
    local duration = prop("duration", 0) or 0
    local pos = prop("time-pos", 0) or 0
    local long = duration >= 3600

    -- Полоса перемотки
    local sy = y0 + 15 * s
    local tw = 74 * s
    local x0, x1 = 12 * s + tw, w - 12 * s - tw
    text(12 * s, sy, 4, 15 * s, C.time, idle and "--:--" or fmt_time(pos, long))
    text(w - 12 * s, sy, 6, 15 * s, C.time, idle and "--:--" or fmt_time(duration, long))

    local seek = add_el("seek", x0 - 6 * s, sy - 9 * s, (x1 - x0) + 12 * s, 18 * s, { x0 = x0, x1 = x1 })
    local seek_hover = st.hover and in_rect(seek, st.mx, st.my) or st.dragging == "seek"
    local th = (seek_hover and 7 or 5) * s
    shape(C.track, rrect_path(x0, sy - th / 2, x1 - x0, th, th / 2))
    if duration > 0 then
        local cache = prop("demuxer-cache-time", 0) or 0
        if cache > pos then
            local cw = (x1 - x0) * clamp(cache / duration, 0, 1)
            shape(C.cache, rrect_path(x0, sy - th / 2, cw, th, th / 2))
        end
        local frac = clamp(pos / duration, 0, 1)
        local fw = (x1 - x0) * frac
        if fw > 0 then shape(C.accent, rrect_path(x0, sy - th / 2, fw, th, th / 2)) end
        if seek_hover then
            shape(C.line, circle_path(x0 + fw, sy, 7.5 * s))
            shape(C.knob, circle_path(x0 + fw, sy, 6.5 * s))
            -- Подсказка со временем над курсором
            local hx = clamp(st.mx, x0, x1)
            local t = (hx - x0) / (x1 - x0) * duration
            local label = fmt_time(t, long)
            local lw = (#label * 7.2 + 14) * s
            local lx = clamp(hx - lw / 2, 2 * s, w - lw - 2 * s)
            shape(C.tipbg, rrect_path(lx, sy - 36 * s, lw, 22 * s, 5 * s), "20")
            text(lx + lw / 2, sy - 25 * s, 5, 13 * s, C.tiptext, label)
        end
    end

    -- Кнопки
    local cy = y0 + 43 * s
    local bs = 34 * s
    local x = 10 * s + bs / 2
    local many = prop("playlist-count", 0) > 1
    if many then
        button("prev", "prev", x, cy, bs); x = x + bs + 4 * s
    end
    local paused = prop("pause", false) or idle or prop("eof-reached", false)
    button("play", paused and "play" or "pause", x, cy, bs); x = x + bs + 4 * s
    if many then
        button("next", "next", x, cy, bs); x = x + bs + 4 * s
        local ppos, pcount = prop("playlist-pos", 0) + 1, prop("playlist-count", 0)
        text(x + 4 * s, cy, 4, 13 * s, C.subtle, ppos .. " / " .. pcount)
        x = x + 56 * s
    end

    local speed = prop("speed", 1)
    if math.abs(speed - 1) > 1e-3 then
        local sw = 48 * s
        local e = add_el("speed", x, cy - 12 * s, sw, 24 * s)
        local hov = st.hover and in_rect(e, st.mx, st.my)
        shape(hov and C.hover or "DFDFDF", rrect_path(e.x, e.y, sw, 24 * s, 12 * s))
        text(x + sw / 2, cy, 5, 13 * s, hov and C.accent or C.text, fmt_speed(speed))
    end

    -- Справа: громкость и полный экран
    -- Кнопка полного экрана крупнее остальных, а её зона клика доходит до правого
    -- нижнего угла окна: можно просто увести курсор в угол и кликнуть.
    local fbs = 44 * s
    local fx = w - 8 * s - fbs / 2
    local fs = prop("fullscreen", false)
    local ftop = y0 + 24 * s
    button("fs", fs and "windowed" or "fullscreen", fx, cy, fbs,
        { fx - fbs / 2, ftop, w - (fx - fbs / 2), h - ftop }, 1.3)

    local vol = prop("volume", 100)
    local vmax = prop("volume-max", 100)
    local muted = prop("mute", false)
    local vw = 92 * s
    local vx1 = fx - fbs / 2 - 14 * s
    local vx0 = vx1 - vw
    local ve = add_el("vol", vx0 - 6 * s, cy - 10 * s, vw + 12 * s, 20 * s, { x0 = vx0, x1 = vx1, max = vmax })
    local vh = 4 * s
    local frac = muted and 0 or clamp(vol / vmax, 0, 1)
    shape(C.track, rrect_path(vx0, cy - vh / 2, vw, vh, vh / 2))
    if frac > 0 then shape(C.accent, rrect_path(vx0, cy - vh / 2, vw * frac, vh, vh / 2)) end
    local vhover = st.hover and in_rect(ve, st.mx, st.my) or st.dragging == "vol"
    local kr = (vhover and 6.5 or 5) * s
    shape(C.line, circle_path(vx0 + vw * frac, cy, kr + 1 * s))
    shape(C.knob, circle_path(vx0 + vw * frac, cy, kr))
    if vhover then
        text(vx0 + vw / 2, cy - 15 * s, 5, 11 * s, C.subtle, math.floor(vol + 0.5) .. "%")
    end
    button("mute", "volume", vx0 - 10 * s - bs / 2, cy, bs, nil, nil, vol, muted)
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

local function render()
    local dim = mp.get_property_native("osd-dimensions")
    if not dim or dim.w == 0 or dim.h == 0 then return end
    st.w, st.h = dim.w, dim.h
    st.scale = clamp(prop("display-hidpi-scale", 1) or 1, 1, 3)
    -- В очень маленьком окне уменьшаем панель, чтобы она влезла.
    if st.w < 560 * st.scale then st.scale = math.max(0.6, st.w / 560) end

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
    overlay.res_x, overlay.res_y = st.w, st.h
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
    "fullscreen", "playlist-count", "playlist-pos", "speed", "osd-dimensions", "display-hidpi-scale",
    "demuxer-cache-time", "volume-max" }) do
    mp.observe_property(p, "native", mark)
end

---------------------------------------------------------------------------
-- Мышь
---------------------------------------------------------------------------

local function seek_to(x, exact)
    local e
    for _, el in ipairs(st.elements) do if el.id == "seek" then e = el end end
    if not e or (prop("duration", 0) or 0) <= 0 then return end
    local pct = clamp((x - e.x0) / (e.x1 - e.x0), 0, 1) * 100
    mp.commandv("seek", tostring(pct), exact and "absolute-percent+exact" or "absolute-percent+keyframes")
end

local function vol_to(x)
    local e
    for _, el in ipairs(st.elements) do if el.id == "vol" then e = el end end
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

local ACTIONS = {
    play = toggle_play,
    prev = function() mp.command("playlist-prev") end,
    next = function() mp.command("playlist-next") end,
    fs = function() mp.command("cycle fullscreen") end,
    mute = function() mp.command("cycle mute") end,
    speed = function() mp.set_property_number("speed", 1) end,
}

mp.observe_property("mouse-pos", "native", function(_, mp_)
    if not mp_ then return end
    local moved = mp_.x ~= st.mx or mp_.y ~= st.my
    st.mx, st.my, st.hover = mp_.x, mp_.y, mp_.hover
    if moved then st.last_move = now() end
    if st.dragging == "seek" then seek_to(st.mx, false) end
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
                st.dragging = "seek"; seek_to(st.mx, false)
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
            seek_to(st.mx, true)
        elseif st.pressed then
            local e = hit(st.mx, st.my)
            if e and e.id == st.pressed and ACTIONS[e.id] then ACTIONS[e.id]() end
        elseif st.down_outside then
            if now() - st.dbl_time < 0.5 then
                -- второй клик двойного щелчка уже обработан как «полный экран»
            elseif prop("idle-active", false) then
                mp.commandv("script-message", "cmp-open")
            else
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
    mp.command("cycle fullscreen")
end)

---------------------------------------------------------------------------
-- Скорость
---------------------------------------------------------------------------

local function set_speed(v)
    mp.set_property_number("speed", v)
    mp.osd_message("Скорость: " .. fmt_speed(v))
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

---------------------------------------------------------------------------
-- Меню по правому клику
---------------------------------------------------------------------------

local function q(s)
    return '"' .. tostring(s):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

local function track_title(t)
    local parts = {}
    local file = t["external-filename"] and (t["external-filename"]:gsub("\\", "/"):match("([^/]+)$") or "")
    if t.title and t.title ~= "" and t.title ~= file then parts[#parts + 1] = t.title end
    if t.lang and t.lang ~= "" then parts[#parts + 1] = t.lang end
    if t.codec then parts[#parts + 1] = t.codec end
    if t["demux-channel-count"] then parts[#parts + 1] = t["demux-channel-count"] .. " кан." end
    if file then parts[#parts + 1] = "файл: " .. file end
    local s = table.concat(parts, " · ")
    return t.id .. ". " .. (s ~= "" and s or "Дорожка")
end

local function checked(c) return c and { "checked" } or {} end

local function tracks_menu(kind, off_title, add_title, add_msg)
    local items = {}
    local any = false
    if off_title then
        local cur = prop(kind == "sub" and "sid" or "aid", "no")
        items[#items + 1] = { title = off_title, cmd = "set " .. (kind == "sub" and "sid" or "aid") .. " no",
            state = checked(cur == false or cur == "no") }
    end
    for _, t in ipairs(prop("track-list", {})) do
        if t.type == kind then
            any = true
            local prop_name = kind == "sub" and "sid" or "aid"
            items[#items + 1] = { title = track_title(t), cmd = "set " .. prop_name .. " " .. t.id,
                state = checked(t.selected) }
        end
    end
    if not any then
        items[#items + 1] = { title = "Нет дорожек", state = { "disabled" } }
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
        if d.name == "auto" then title = "Системное по умолчанию" end
        items[#items + 1] = { title = title, cmd = "set audio-device " .. q(d.name), state = checked(d.name == cur) }
    end
    if #items == 0 then items[1] = { title = "Нет устройств", state = { "disabled" } } end
    return items
end

local ASPECTS = {
    { "Авто", "-1" }, { "16:9", "16:9" }, { "4:3", "4:3" }, { "21:9", "2.333" }, { "16:10", "16:10" },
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
        items[#items + 1] = { title = a[1], cmd = "set video-aspect-override " .. a[2], state = checked(is_cur) }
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
    items[#items + 1] = { title = "Быстрее", cmd = "script-binding cmp_ui/speed-up", shortcut = "]" }
    items[#items + 1] = { title = "Медленнее", cmd = "script-binding cmp_ui/speed-down", shortcut = "[" }
    return items
end

mp.register_script_message("set-speed", function(v) set_speed(tonumber(v) or 1) end)

local function build_menu()
    local has_file = not prop("idle-active", false)
    local function sub(title, items, enabled)
        return { title = title, type = "submenu", submenu = items, state = enabled == false and { "disabled" } or {} }
    end
    return {
        { title = "Открыть файлы…", cmd = "script-message cmp-open", shortcut = "Ctrl+O" },
        { title = "Добавить в плейлист…", cmd = "script-message cmp-add", shortcut = "Ctrl+Shift+O" },
        { type = "separator" },
        sub("Аудиодорожка", tracks_menu("audio", nil, "Добавить аудиодорожку из файла…", "cmp-add-audio"), has_file),
        sub("Субтитры", tracks_menu("sub", "Выключить", "Добавить субтитры из файла…", "cmp-add-sub"), has_file),
        sub("Аудиоустройство", devices_menu()),
        sub("Соотношение сторон", aspect_menu(), has_file),
        sub("Скорость", speed_menu(), has_file),
        { type = "separator" },
        { title = "Полный экран", cmd = "cycle fullscreen", shortcut = "F", state = checked(prop("fullscreen", false)) },
        { type = "separator" },
        { title = "Сделать CMP плеером по умолчанию…", cmd = "script-message cmp-register" },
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
    if t.event == on then open_menu() end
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
    mp.osd_message("Озвучка подключена к видео", 2)
end

mp.observe_property("playlist", "none", function() process_playlist() end)
mp.register_event("file-loaded", attach_now)

---------------------------------------------------------------------------
-- Горячие клавиши
---------------------------------------------------------------------------
-- Заданы здесь, а не в input.conf, чтобы работали сразу и после обновлений.
-- input.conf пользователя имеет приоритет: там можно переназначить что угодно.
-- Буквенные клавиши продублированы для русской и украинской раскладки
-- (mpv получает от Windows символ, а не физическую клавишу).

local function cmd(c) return function() mp.command(c) end end

local KEYS = {
    { { "SPACE", "PLAYPAUSE" }, toggle_play },
    { { "f", "а", "ENTER", "KP_ENTER" }, cmd("cycle fullscreen") },
    { { "ESC" }, cmd("set fullscreen no") },
    { { "RIGHT" }, cmd("seek 5"), true },
    { { "LEFT" }, cmd("seek -5"), true },
    { { "Shift+RIGHT" }, cmd("seek 1 exact"), true },
    { { "Shift+LEFT" }, cmd("seek -1 exact"), true },
    { { "Ctrl+RIGHT" }, cmd("seek 30"), true },
    { { "Ctrl+LEFT" }, cmd("seek -30"), true },
    { { ".", "ю" }, cmd("frame-step"), true },
    { { ",", "б" }, cmd("frame-back-step"), true },
    { { "UP", "WHEEL_UP" }, cmd("add volume 5"), true },
    { { "DOWN", "WHEEL_DOWN" }, cmd("add volume -5"), true },
    { { "m", "ь" }, cmd("cycle mute") },
    { { "ъ", "ї" }, function() mp.command("script-binding cmp_ui/speed-up") end, true },
    { { "х" }, function() mp.command("script-binding cmp_ui/speed-down") end, true },
    { { "PGDWN", "n", "т" }, cmd("playlist-next") },
    { { "PGUP", "p", "з" }, cmd("playlist-prev") },
    { { "a", "ф" }, cmd("cycle audio") },
    { { "s", "ы", "і" }, cmd("cycle sub") },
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
