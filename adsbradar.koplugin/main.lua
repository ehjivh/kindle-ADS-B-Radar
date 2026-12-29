--[[--
Kindle ADS-B Radar（adsbradar.koplugin）――v1.2.6（SPEC.md）。

横置きE-Inkレーダー：任意またはプリセットの空域中心の周囲の航空機を表示し、
背景地図は国土地理院・最適化ベクトルタイルから端末内で生成して
キャッシュする。航空機データはadsb.fiから取得する
（個人・非商用利用のみ。施設での公開展示には使わない）。

機能：プロファイル、地図更新（差分確認と容量上限）、
レーダー、便詳細（高度履歴スパークラインとadsbdb推定経路）、
空港・滑走路オーバーレイ（利用者が配置したOurAirports抽出JSON）、
キャッシュ管理、GitHub Releasesによる自己更新、ダークモード、設定、
空港発着表（AirLabs、キー未設定時はadsb.fi近傍推定）。
無印Kindle第7世代（800x600・167ppi）向け軽量モード
（自動判定・手動切替、フォントのDPI補正）を持つ。
Phase 4（ISS等）は実装しない。
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local PluginShare = require("pluginshare")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

-- 内部モジュールはmain.luaの読み込み中にrequireしなければならない。
-- プラグインフォルダがpackage.path上にあるのはその間だけである。名前には
-- adsbradar_接頭辞を付ける。package.loadedがプラグイン間で共有され、
-- 衝突が実機で確認されたためである（ISC Remote、2026-12-17）。
local Profiles = require("adsbradar_profiles")
local Adsb = require("adsbradar_adsb")
local Projection = require("adsbradar_projection")
local MVT = require("adsbradar_mvt")
local TileCache = require("adsbradar_tilecache")
local Background = require("adsbradar_background")
local History = require("adsbradar_history")
local Route = require("adsbradar_route")
local Airports = require("adsbradar_airports")
local Update = require("adsbradar_update")
local AirLabs = require("adsbradar_airlabs")
local DeviceLogic = require("adsbradar_device")

local Screen = Device.screen
local VERSION = "1.2.6"

-- 実行中コード（このmain.lua）の場所を読み込み時に捕捉する。
-- 自己更新の対象フォルダは、標準パスを仮定せずここから導出
-- する。フォルダ名や配置場所が標準と違っても更新できる
-- （2026-12-19実機：標準パスに無く退避に失敗した）。
local plugin_source_info = debug and debug.getinfo
    and debug.getinfo(1, "S") or nil
local PLUGIN_SOURCE = plugin_source_info
    and plugin_source_info.source or nil

-- 色は描画のたびに参照される変数で持つ。ダークモードでは
-- 前景（BLACK）と背景（WHITE）、薄い灰と濃い灰を入れ替える
-- だけで全画面が反転する。GRAYは中間階調のため共通である。
local COLOR_BLACK = Blitbuffer.COLOR_BLACK
local COLOR_WHITE = Blitbuffer.COLOR_WHITE
local COLOR_GRAY = Blitbuffer.COLOR_GRAY
    or Blitbuffer.COLOR_DARK_GRAY or COLOR_BLACK
local COLOR_LIGHT_GRAY = Blitbuffer.COLOR_LIGHT_GRAY or COLOR_GRAY
local COLOR_DARK_GRAY = Blitbuffer.COLOR_DARK_GRAY or COLOR_GRAY
local BLACK = COLOR_BLACK
local WHITE = COLOR_WHITE
local GRAY = COLOR_GRAY
local LIGHT_GRAY = COLOR_LIGHT_GRAY
local DARK_GRAY = COLOR_DARK_GRAY
local DARK_MODE = false

-- 項目ラベル用の濃い灰（#333相当）。COLOR_DARK_GRAYは実機では
-- 薄く見えるため、Color8で直接指定し、使えない環境では
-- COLOR_DARK_GRAYへ落とす。ダークモードでは薄い灰（#CCC相当）。
local function label_gray(dark)
    if Blitbuffer.Color8 then
        local ok, color = pcall(Blitbuffer.Color8,
            dark and 0xCC or 0x33)
        if ok and color then return color end
    end
    return dark and COLOR_LIGHT_GRAY or COLOR_DARK_GRAY
end
local LABEL_GRAY = label_gray(false)

local function apply_palette(dark)
    DARK_MODE = dark and true or false
    if DARK_MODE then
        BLACK = COLOR_WHITE
        WHITE = COLOR_BLACK
        LIGHT_GRAY = COLOR_DARK_GRAY
        DARK_GRAY = COLOR_LIGHT_GRAY
    else
        BLACK = COLOR_BLACK
        WHITE = COLOR_WHITE
        LIGHT_GRAY = COLOR_LIGHT_GRAY
        DARK_GRAY = COLOR_DARK_GRAY
    end
    GRAY = COLOR_GRAY
    LABEL_GRAY = label_gray(DARK_MODE)
end

-- 4ビット階調（0=黒〜15=白）からBlitbufferの色への変換。
-- 背景スパンは階調値で保存されるため、ダークモードでは
-- 描画時に明暗を読み替える（再生成は不要）。水域の塗り
-- （12）は黒地よりわずかに明るい濃灰、海岸線（4）は白、
-- 道路（10）は中灰、鉄道（6）は薄灰として黒地で判読できる
-- 濃淡にする。
local GRAY4_LIGHT = {
    [0] = COLOR_BLACK, [4] = COLOR_DARK_GRAY,
    [6] = COLOR_DARK_GRAY, [8] = COLOR_GRAY,
    [9] = COLOR_GRAY, [10] = COLOR_LIGHT_GRAY,
    [12] = COLOR_LIGHT_GRAY, [15] = COLOR_WHITE,
}
local GRAY4_DARK = {
    [0] = COLOR_WHITE, [4] = COLOR_WHITE,
    [6] = COLOR_LIGHT_GRAY, [8] = COLOR_GRAY,
    [9] = COLOR_GRAY, [10] = COLOR_GRAY,
    [12] = COLOR_DARK_GRAY, [15] = COLOR_BLACK,
}
local function gray4_color(g)
    if DARK_MODE then
        return GRAY4_DARK[g] or COLOR_GRAY
    end
    return GRAY4_LIGHT[g] or COLOR_GRAY
end

local RANGES = Projection.RANGES_KM
local BATTERY_STOP_PERCENT = 15
-- 一時通知が自動で消えるまでの秒数と、消えない警告文。
local NOTICE_SECONDS = 5
local CORRUPT_NOTICE = "profiles.json が壊れているため、組み込み"
    .. "プリセットで起動した。ファイルは上書きしていない。"

local DEFAULTS = {
    range_km = nil, -- nil：開くときにプロファイルの既定値を使う
    write_back_range = true,
    max_labels = 20,
    show_ground = true,
    dark_mode = false,
    show_airports = true, -- 空港データ配置時のみ効く
    units = "ftkt", -- または"metric"
    layer_water = "auto", -- auto／on／off
    layer_admin = "auto",
    layer_road = "auto",
    layer_rail = "auto",
    layer_river = "auto",
    interval_mains = 20,
    interval_battery = 60,
    power_mode = "auto", -- mains／battery／auto
    airport_iata = "KIX", -- 空港タブの選択空港
    airport_api_enabled = true, -- AirLabs API利用（OFFで近傍推定）
    airport_codeshare_aggregate = true, -- コードシェア便の集約
    airport_hide_past = false, -- 10分以上前の過去便を非表示
    airport_auto_refresh = false, -- 空港タブ表示中の自動更新
    light_mode = "auto", -- auto／on／off（軽量モード）
}

--------------------------------------------------------------------------
-- ファイルシステム補助
--------------------------------------------------------------------------

local function data_dir()
    return DataStorage:getFullDataDir() .. "/settings/adsbradar"
end

-- プラグインフォルダの実配置先。実行中コードの場所から導出し、
-- 取れない場合だけ標準パスへ落とす。
local function plugin_dir()
    local base = DataStorage:getFullDataDir()
    return Update.plugin_dir_from_source(PLUGIN_SOURCE,
        base .. "/plugins/adsbradar.koplugin", base)
end

local function ensure_dir(dir)
    os.execute("mkdir -p '" .. dir:gsub("'", "'\\''") .. "'")
end

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return text
end

-- 原子的な保存：同じディレクトリへ一時ファイルを書いてから名前を変更する。
local function write_file_atomic(path, text)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    f:write(text)
    f:close()
    if not os.rename(tmp, path) then
        os.remove(tmp)
        return false
    end
    return true
end

local function shell_output(cmd)
    local ok, out = pcall(function()
        local pipe = io.popen(cmd .. " 2>/dev/null")
        if not pipe then return nil end
        local text = pipe:read("*a")
        pipe:close()
        return text
    end)
    if not ok or not out then return nil end
    out = out:gsub("%s+$", "")
    if out == "" then return nil end
    return out
end

-- ディレクトリ直下のファイル名一覧。無ければ空一覧。
-- KOReader同梱のlfsを優先し、無ければlsコマンドへ落とす。
local function list_dir(dir)
    local names = {}
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs and lfs.dir then
        local ok_dir, iter, state = pcall(lfs.dir, dir)
        if ok_dir and iter then
            for name in iter, state do
                if name ~= "." and name ~= ".." then
                    names[#names + 1] = name
                end
            end
            return names
        end
    end
    local out = shell_output(
        "ls -1 '" .. dir:gsub("'", "'\\''") .. "'")
    if out then
        for name in out:gmatch("[^\n]+") do
            names[#names + 1] = name
        end
    end
    return names
end

local function file_size(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:close()
    return size
end

-- バイト数の表示（KB／MB、1桁）。
local function fmt_bytes(bytes)
    if not bytes then return "不明" end
    if bytes < 1024 then
        return bytes .. "B"
    elseif bytes < 1024 * 1024 then
        return string.format("%.0fKB", bytes / 1024)
    end
    return string.format("%.1fMB", bytes / 1048576)
end

--------------------------------------------------------------------------
-- 設定（settings/adsbradar/配下のsettings.lua）
--------------------------------------------------------------------------

local Settings = {}
Settings.__index = Settings

function Settings:new()
    ensure_dir(data_dir())
    local o = {
        store = LuaSettings:open(data_dir() .. "/settings.lua"),
        data = {},
    }
    setmetatable(o, self)
    for k, v in pairs(DEFAULTS) do
        local saved = o.store:readSetting(k)
        if saved ~= nil then
            o.data[k] = saved
        else
            o.data[k] = v
        end
    end
    return o
end

function Settings:get(key)
    return self.data[key]
end

function Settings:set(key, value)
    self.data[key] = value
    self.store:saveSetting(key, value)
    self.store:flush()
end

--------------------------------------------------------------------------
-- 描画補助
--------------------------------------------------------------------------

-- フォントのポイント数へ掛けるDPI補正倍率。呼び出し側の
-- sizeは「名目サイズ×レイアウト倍率（ピクセル比）」であり、
-- ポイント指定はKOReaderがパネルDPIで換算するため、低DPI
-- 端末では文字だけ二重に縮む。Frame:_layoutが端末DPIから
-- 300/DPI倍（上限1.8、下限1）をここへ設定し、物理的な
-- 文字サイズをPW3（300ppi）と同等に保つ。PW3では1倍で
-- 従来と完全に同じ描画になる。軽量モードのON／OFFとは
-- 独立に、DPIだけで決まる。
local font_factor = 1

local function face_for(bold, size)
    return Font:getFace(bold and "tfont" or "cfont",
        math.max(6, math.floor(size * font_factor + 0.5)))
end

-- 文字を縮める場合の下限（呼び出し側のsize単位）。
-- PW3では従来どおり11、低DPI端末では物理サイズが同じに
-- なるよう補正倍率で割る（800x600では約6.1）。
local function min_font_size()
    return 11 / font_factor
end

local function text_dimen(text, size, bold)
    local face = face_for(bold, size)
    local w = TextWidget:new{ text = text, face = face }
    local dimen = w:getSize()
    if w.free then w:free() end
    return dimen
end

local function draw_text(bb, text, x, y, size, bold, color)
    local face = face_for(bold, size)
    local w = TextWidget:new{
        text = text, face = face, fgcolor = color or BLACK,
    }
    local dimen = w:getSize()
    w:paintTo(bb, x, y)
    if w.free then w:free() end
    return dimen
end

local function draw_text_centered(bb, text, cx, y, size, bold, color)
    local dimen = text_dimen(text, size, bold)
    draw_text(bb, text, math.floor(cx - dimen.w / 2), y,
        size, bold, color)
    return dimen
end

-- max_wに収まるよう省略記号付きで切り詰める（バイト単位であり、UTF-8列を
-- 切る可能性があるため、先行バイト境界まで戻す）。
local function fit_text(text, size, bold, max_w)
    if text_dimen(text, size, bold).w <= max_w then
        return text
    end
    local s = text
    while #s > 0 do
        s = s:sub(1, #s - 1)
        -- 末尾のUTF-8継続バイトを落とす
        while #s > 0 do
            local b = s:byte(#s)
            if b >= 0x80 and b < 0xC0 then
                s = s:sub(1, #s - 1)
            else
                break
            end
        end
        if text_dimen(s .. "…", size, bold).w <= max_w then
            return s .. "…"
        end
    end
    return "…"
end

local function draw_fit(bb, text, x, y, max_w, size, bold, color)
    return draw_text(bb, fit_text(text, size, bold, max_w),
        x, y, size, bold, color)
end

-- 省略記号は端末フォントに無く文字化けするため使わず、
-- max_wに収まる文字サイズを求める。下限は物理サイズで
-- PW3の11相当とし、刻みも補正倍率に合わせて細かくする
-- （PW3では下限11・刻み1で従来どおり）。
local function fit_font_size(text, max_w, size, bold)
    local s = size
    local floor_size = min_font_size()
    local step = 1 / font_factor
    while s > floor_size
            and text_dimen(text, s, bold).w > max_w do
        s = math.max(floor_size, s - step)
    end
    return s
end

-- 表のセル用。収まるまで字を少しずつ小さくして全文を描く。
local function draw_cell(bb, text, x, y, max_w, size, bold, color)
    local s = fit_font_size(text, max_w, size, bold)
    return draw_text(bb, text, x, y, s, bold, color)
end

-- 文字列をmax_w幅で最大max_lines行へ折り返す。まず「 / 」の
-- 区切りで分け、それでも収まらなければUTF-8文字単位で分ける。
-- 最終行にも収まらない分は省略記号で切り詰める。
local function wrap_text(text, size, bold, max_w, max_lines)
    if text_dimen(text, size, bold).w <= max_w then
        return { text }
    end
    local parts = {}
    local rest = text
    while true do
        local s, e = rest:find(" / ", 1, true)
        if not s then
            parts[#parts + 1] = rest
            break
        end
        parts[#parts + 1] = rest:sub(1, s - 1)
        rest = rest:sub(e + 1)
    end
    local lines = {}
    local cur = ""
    for _, part in ipairs(parts) do
        local candidate = cur == "" and part
            or (cur .. " / " .. part)
        if text_dimen(candidate, size, bold).w <= max_w then
            cur = candidate
        else
            if cur ~= "" then
                lines[#lines + 1] = cur
            end
            cur = part
        end
    end
    if cur ~= "" then
        lines[#lines + 1] = cur
    end
    -- 1行がまだ幅を超える場合は文字単位で割る。
    local split = {}
    for _, line in ipairs(lines) do
        while text_dimen(line, size, bold).w > max_w do
            local cut = #line
            while cut > 1 and text_dimen(line:sub(1, cut),
                    size, bold).w > max_w do
                cut = cut - 1
                while cut > 1 do
                    local b = line:byte(cut + 1)
                    if b and b >= 0x80 and b < 0xC0 then
                        cut = cut - 1
                    else
                        break
                    end
                end
            end
            split[#split + 1] = line:sub(1, cut)
            line = line:sub(cut + 1):gsub("^%s+", "")
            if line == "" then break end
        end
        if line ~= "" then
            split[#split + 1] = line
        end
    end
    if #split > max_lines then
        local kept = {}
        for i = 1, max_lines - 1 do
            kept[i] = split[i]
        end
        local tail = {}
        for i = max_lines, #split do
            tail[#tail + 1] = split[i]
        end
        kept[max_lines] = fit_text(table.concat(tail, " "),
            size, bold, max_w)
        return kept
    end
    return split
end

-- 出典・利用条件の本文用折り返し。省略記号は使わず全文を
-- 残す。パスは「/」の直後で改行できるよう、英数字の区間と
-- 後続のスラッシュを1トークンとし、日本語は1文字ずつ扱う。
-- 先頭の字下げは継続行にも付ける。1トークン自体が幅を
-- 超える場合だけ、そのトークンを文字単位で割る。
local function wrap_info_text(text, size, bold, max_w)
    local prefix = ""
    local rest = text
    local full_space = "\227\128\128" -- 全角スペース
    while rest:sub(1, #full_space) == full_space do
        prefix = prefix .. full_space
        rest = rest:sub(#full_space + 1)
    end
    local ascii_prefix = rest:match("^ +")
    if ascii_prefix then
        prefix = prefix .. ascii_prefix
        rest = rest:sub(#ascii_prefix + 1)
    end
    if rest == "" then return { prefix } end

    local function utf8_len(b)
        if b < 0x80 then return 1 end
        if b >= 0xF0 then return 4 end
        if b >= 0xE0 then return 3 end
        if b >= 0xC0 then return 2 end
        return 1
    end
    local function char_at(s, i)
        local len = utf8_len(s:byte(i))
        return s:sub(i, i + len - 1), i + len
    end

    local tokens = {}
    local i = 1
    while i <= #rest do
        local ch, nxt = char_at(rest, i)
        if ch:match("^[%w_%.%-]$") then
            local j = i
            while j <= #rest do
                local c, after = char_at(rest, j)
                if not c:match("^[%w_%.%-]$") then break end
                j = after
            end
            local token = rest:sub(i, j - 1)
            -- スラッシュは区間の末尾に付け、改行位置を
            -- パスの区切り直後へ寄せる。
            if rest:sub(j, j) == "/" then
                token = token .. "/"
                j = j + 1
            end
            tokens[#tokens + 1] = token
            i = j
        else
            tokens[#tokens + 1] = ch
            i = nxt
        end
    end

    local lines = {}
    local cur = prefix
    local function flush()
        lines[#lines + 1] = cur:gsub(" +$", "")
        cur = prefix
    end
    for _, token in ipairs(tokens) do
        if token == " " and cur == prefix then
            -- 行頭の半角スペースは字下げと重なるため落とす。
        elseif text_dimen(cur .. token, size, bold).w <= max_w then
            cur = cur .. token
        else
            if cur ~= prefix then flush() end
            if token == " " then
                -- 次行の先頭へ半角スペースを持ち越さない。
            elseif text_dimen(cur .. token, size, bold).w
                    <= max_w then
                cur = cur .. token
            else
                -- 長いファイル名等は文字単位で割る。
                local j = 1
                while j <= #token do
                    local ch, nxt = char_at(token, j)
                    if cur ~= prefix and text_dimen(
                            cur .. ch, size, bold).w > max_w then
                        flush()
                    end
                    cur = cur .. ch
                    j = nxt
                end
            end
        end
    end
    if cur ~= prefix or #lines == 0 then
        lines[#lines + 1] = cur:gsub(" +$", "")
    end
    return lines
end

-- 縁取り付きで文字を描く。背景地図の上に不透明な地を
-- 敷かず、字形の周囲だけを背景色で抜くため、地図の線が文字の
-- 隙間から見える（2026-12-19実機確認）。縁取り色のウィジェットは
-- 1行につき1個作って斜め4方向へずらして描き、最後に本色を
-- 重ねる。strong時は上下左右も加えた8方向で縁を太くする。
local function draw_text_halo(bb, text, x, y, size, bold, color,
        strong)
    local face = face_for(bold, size)
    local w = TextWidget:new{
        text = text, face = face, fgcolor = WHITE,
    }
    local offsets = { {-1, -1}, {1, -1}, {-1, 1}, {1, 1} }
    if strong then
        offsets[#offsets + 1] = {0, -1}
        offsets[#offsets + 1] = {0, 1}
        offsets[#offsets + 1] = {-1, 0}
        offsets[#offsets + 1] = {1, 0}
    end
    for _, o in ipairs(offsets) do
        w:paintTo(bb, x + o[1], y + o[2])
    end
    if w.free then w:free() end
    return draw_text(bb, text, x, y, size, bold, color)
end

local function in_rect(x, y, rect)
    return rect and x >= rect.x and x < rect.x + rect.w
        and y >= rect.y and y < rect.y + rect.h
end

-- 正方形ブラシによるBresenham線。この実機のBlitbufferにはpaintLineが
-- 無い（Phase 0で確認）。`spans`が与えられた場合、各ブラシの
-- 押印は背景キャッシュ用のスパンとしても記録される。
local function draw_line(bb, x1, y1, x2, y2, brush, color, spans, gray4)
    local dx = math.abs(x2 - x1)
    local dy = -math.abs(y2 - y1)
    local sx = x1 < x2 and 1 or -1
    local sy = y1 < y2 and 1 or -1
    local err = dx + dy
    local x, y = x1, y1
    local half = math.floor(brush / 2)
    while true do
        if bb then
            bb:paintRect(x - half, y - half, brush, brush, color)
        end
        if spans then
            spans[#spans + 1] = {
                y = y - half, x = x - half, w = brush, g = gray4,
            }
            if brush > 1 then
                for i = 1, brush - 1 do
                    spans[#spans + 1] = {
                        y = y - half + i, x = x - half,
                        w = brush, g = gray4,
                    }
                end
            end
        end
        if x == x2 and y == y2 then break end
        local e2 = 2 * err
        if e2 >= dy then err = err + dy; x = x + sx end
        if e2 <= dx then err = err + dx; y = y + sy end
    end
end

local function draw_circle(bb, cx, cy, r, brush, color)
    local steps = math.max(36, math.floor(2 * math.pi * r / 4))
    local px, py = cx + r, cy
    for i = 1, steps do
        local a = 2 * math.pi * i / steps
        local x = math.floor(cx + r * math.cos(a) + 0.5)
        local y = math.floor(cy + r * math.sin(a) + 0.5)
        draw_line(bb, px, py, x, y, brush, color)
        px, py = x, y
    end
end

--------------------------------------------------------------------------
-- HTTP（同期。リクエストごとに新しいltn12シンクを使う。astroframeの教訓）
--------------------------------------------------------------------------

local function https_get(url, extra_headers, timeout_s)
    local ok_mod, https = pcall(require, "ssl.https")
    if not ok_mod then
        return nil, nil, "ssl.https unavailable"
    end
    local ltn12 = require("ltn12")
    local ok_sock, socket = pcall(require, "socket")
    if ok_sock and socket then
        socket.TIMEOUT = timeout_s or 15
    end
    if https.TIMEOUT then
        https.TIMEOUT = timeout_s or 15
    end
    for _ = 1, 5 do
        local chunks = {}
        local headers = {
            ["User-Agent"] = "adsbradar/" .. VERSION
                .. " (Kindle; personal, non-commercial)",
        }
        if extra_headers then
            for k, v in pairs(extra_headers) do
                headers[k] = v
            end
        end
        local ok, code, resp_headers = https.request{
            url = url,
            sink = ltn12.sink.table(chunks),
            redirect = false,
            headers = headers,
        }
        if not ok then
            return nil, nil, tostring(code)
        end
        if code == 200 or code == 304 then
            return table.concat(chunks), code, resp_headers
        end
        local location = resp_headers
            and (resp_headers.location or resp_headers.Location)
        if (code == 301 or code == 302 or code == 303
                or code == 307 or code == 308) and location then
            url = location
        else
            return nil, code, "HTTP " .. tostring(code)
        end
    end
    return nil, nil, "redirect loop"
end

--------------------------------------------------------------------------
-- 推定経路照会用の非ブロッキングHTTPS
--
-- 同期リクエストでは照会中にタップを処理できず、戻る操作も
-- 中止ボタンも効かない。そのため照会だけは、非ブロッキング
-- ソケットとLuaSecのハンドシェイクをscheduleInポーリングで
-- 少しずつ進め、各段の合間に中止フラグを確認する。
-- トランスポートの各段は "done"／"wait"／"error" を返し、
-- 受信段は "data"（第2戻り値が断片）／"closed" も返す。
-- モジュールが無い、または段が即座に失敗した場合は、従来の
-- 同期リクエストへフォールバックする（その間は中止できない）。
--------------------------------------------------------------------------

local function route_transport_factory(host, port)
    local ok_sock, socket = pcall(require, "socket")
    local ok_ssl, ssl = pcall(require, "ssl")
    if not ok_sock or not socket or not socket.tcp
            or not ok_ssl or not ssl or not ssl.wrap then
        return nil
    end
    local tcp = socket.tcp()
    if not tcp then return nil end
    tcp:settimeout(0)
    local conn = {
        tcp = tcp, wrapped = nil, connect_started = false,
        send_offset = 1,
    }
    function conn:connect_step()
        if not self.connect_started then
            self.connect_started = true
            local ok, err = self.tcp:connect(host, port)
            if ok then return "done" end
            if err == "timeout" then return "wait" end
            return "error", err
        end
        -- 非ブロッキング接続の完了は書き込み可能で判定し、
        -- ソケットエラーが残っていれば失敗とする。
        local _, writable = socket.select(nil, { self.tcp }, 0)
        if writable and writable[1] == self.tcp then
            local err = self.tcp:getoption("error")
            if err then return "error", err end
            return "done"
        end
        return "wait"
    end
    function conn:handshake_step()
        if not self.wrapped then
            local wrapped, err = ssl.wrap(self.tcp, {
                mode = "client",
                protocol = "any",
                verify = "none",
                options = { "all", "no_sslv2", "no_sslv3" },
            })
            if not wrapped then return "error", err end
            self.wrapped = wrapped
            wrapped:settimeout(0)
            if wrapped.sni then
                pcall(wrapped.sni, wrapped, host)
            end
        end
        local ok, err = self.wrapped:dohandshake()
        if ok then return "done" end
        if err == "wantread" or err == "wantwrite" then
            return "wait"
        end
        return "error", err
    end
    function conn:send_step(data)
        local idx, err, partial = self.wrapped:send(
            data, self.send_offset)
        if idx then
            if idx >= #data then return "done" end
            self.send_offset = idx + 1
            return "wait"
        end
        if partial then
            self.send_offset = partial + 1
        end
        if err == "wantwrite" or err == "timeout" then
            return "wait"
        end
        return "error", err
    end
    function conn:receive_step()
        local chunk, err, partial = self.wrapped:receive(4096)
        if chunk then return "data", chunk end
        if partial and #partial > 0 then
            return "data", partial
        end
        if err == "closed" then return "closed" end
        if err == "wantread" or err == "timeout" then
            return "wait"
        end
        return "error", err
    end
    function conn:close()
        if self.wrapped then
            pcall(function() self.wrapped:close() end)
        end
        pcall(function() self.tcp:close() end)
    end
    return conn
end

local function network_connected()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr then
        return true -- 不明：リクエストに判断させる
    end
    if NetworkMgr.isConnected then
        local ok2, connected = pcall(function()
            return NetworkMgr:isConnected()
        end)
        if ok2 then return connected and true or false end
    end
    return true
end

local function battery_info()
    local ok, capacity, charging = pcall(function()
        local powerd = Device:getPowerDevice()
        return powerd:getCapacity(), powerd:isCharging()
    end)
    if not ok or capacity == nil then
        return nil, false
    end
    return capacity, charging
end

-- フロントライトの実値。端末全体の設定であるため、値は
-- プラグイン側へ保存せず、表示のたびに実値を読む
-- （astroframeの電源デバイス経由の実装を参考にした）。
-- 使えない環境ではnilを返し、設定行を無効表示にする。
local function frontlight_state()
    local ok, state = pcall(function()
        local powerd = Device:getPowerDevice()
        if not powerd or not powerd.setIntensity then
            return nil
        end
        local cur = nil
        if powerd.frontlightIntensity then
            cur = powerd:frontlightIntensity()
        end
        if cur == nil then cur = powerd.fl_intensity end
        local min_v = powerd.fl_min_intensity
            or powerd.min_intensity or 0
        local max_v = powerd.fl_max_intensity
            or powerd.max_intensity or 24
        cur = tonumber(cur)
        min_v = tonumber(min_v)
        max_v = tonumber(max_v)
        if not cur or not min_v or not max_v
                or max_v <= min_v then
            return nil
        end
        cur = math.max(min_v, math.min(max_v, cur))
        return {
            powerd = powerd, cur = cur,
            min = min_v, max = max_v,
            percent = math.floor(
                (cur - min_v) / (max_v - min_v) * 100 + 0.5),
        }
    end)
    if not ok then return nil end
    return state
end

-- 明るさを1段変える。dirは-1（暗く）または1（明るく）。
-- 上下限ではそれ以上変わらない。保存はしない。
local function frontlight_adjust(dir)
    local state = frontlight_state()
    if not state then return nil end
    local step = math.max(1, math.floor(
        (state.max - state.min) / 12 + 0.5))
    local nxt = math.max(state.min, math.min(state.max,
        state.cur + dir * step))
    if nxt ~= state.cur then
        pcall(function() state.powerd:setIntensity(nxt) end)
    end
    return frontlight_state()
end

--------------------------------------------------------------------------
-- フレームウィジェット
--------------------------------------------------------------------------

local Frame = InputContainer:extend{
    name = "adsbradar_frame",
    plugin = nil,
    on_close = nil,
}

function Frame:init()
    self.dimen = Geom:new{
        x = 0, y = 0,
        w = Screen:getWidth(), h = Screen:getHeight(),
    }
    self.settings = Settings:new()
    apply_palette(self.settings:get("dark_mode"))
    self.closed = false
    self.timers = {}
    self.buttons = {}
    self.screen_id = "radar" -- radar／flight／airport／selector／profiles／settings／info
    self.generation = 0
    self.aircraft = {}
    self.selected_hex = nil
    self.history = History.new()
    self.history:set_max_points(
        DeviceLogic.history_max_points(self:_light_mode()))
    self.detail_ac = nil -- 便詳細の最終既知スナップショット
    self.detail_seen_at = nil -- その機体を最後に見た取得時刻
    self.detail_pos_full = false -- 位置のフル桁表示（行タップで切替）
    self.route_cache = {} -- callsign -> {at=, route=}（メモリ内のみ）
    self.route_state = nil -- {callsign=, status=, route=}
    self.route_job = nil -- 実行中の非ブロッキング照会
    self.route_gen = 0 -- 中止・画面離脱で進み、遅れた結果を捨てる
    self.route_async_broken = false -- 非ブロッキング照会が使えないと判明
    self.nearby_route_queue = nil -- 近傍推定の行経路照会キュー
    self.nearby_route_sig = nil -- 照会済み・照会中の表示ページの署名
    self.nearby_route_unavailable = false -- 行では照会しない状態
    self.fetched_at = nil
    self.fetch_state = "idle" -- idle／fetching／ok／failed／offline／battery_stop
    self.fetch_error = nil
    self.failures = 0
    self.paint_count = 0
    self.bg = nil -- {key=, bb=, spans=, size=}
    self.bg_state = "none" -- none／ready／missing／generating
    self.map_update = nil
    self.airports = nil -- Airports.parseの結果
    self.airports_state = "missing" -- missing／corrupt／ready
    self.tile_cap_bytes = TileCache.CAP_BYTES
    -- 空港タブ（AirLabs発着表／近傍推定、仕様書6.4）。
    self.airport_direction = "arr" -- arr／dep／ground（地上は推定時のみ）
    self.airport_view = "list" -- list／select
    self.airport_page = 1
    self.airport_select_page = 1
    self.airport_search = nil -- 空港選択の絞り込み文字列
    self.airport_cache = {} -- IATA -> 取得結果（メモリ内のみ）
    self.airport_state = "idle" -- idle／fetching／ok／failed／offline
    self.airport_error = nil
    self.airport_mode = nil -- airlabs／nearby（直近取得の方式）
    self.airport_gen = 0 -- 空港切替・離脱で進み、遅れた結果を捨てる
    self.airport_query_count = 0 -- セッション内のAirLabs照会数
    self.airport_auto_task = nil
    self.info_page = 1 -- 出典・利用条件の左ペインのページ
    self.notice = nil
    self.notice_seq = 0
    self.notice_task = nil
    self:_load_profiles()
    self:_load_airports()
    local profile = self:_current_profile()
    self.range_km = profile.default_range_km
    self:registerTouchZones({
        {
            id = "adsbradar_tap",
            ges = "tap",
            screen_zone = { ratio_x = 0, ratio_y = 0,
                ratio_w = 1, ratio_h = 1 },
            handler = function(ges) return self:onTap(ges) end,
        },
    })
    self:_sync_keep_awake()
    if self.profiles_corrupt then
        self:_set_notice(CORRUPT_NOTICE, true)
    end
    self:_schedule(0.3, function()
        self:_ensure_background()
        self:_fetch_now()
    end)
    self:_schedule_tick()
end

-- 画面寸法。取得できない場合は基準パネル寸法へ落とし、
-- 判定や描画を壊さない。
function Frame:_screen_size()
    local ok, w, h = pcall(function()
        return Screen:getWidth(), Screen:getHeight()
    end)
    if ok and tonumber(w) and tonumber(h)
            and w > 0 and h > 0 then
        return w, h
    end
    return DeviceLogic.REFERENCE_W, DeviceLogic.REFERENCE_H
end

-- 端末モデル名。取得できない場合はnil（解像度だけで判定）。
function Frame:_device_model()
    local ok, model = pcall(function() return Device.model end)
    if ok and type(model) == "string" and model ~= "" then
        return model
    end
    local ok2, model2 = pcall(function()
        if Device.getModel then return Device:getModel() end
        return nil
    end)
    if ok2 and type(model2) == "string" and model2 ~= "" then
        return model2
    end
    return nil
end

-- パネルDPI。端末から取得し、取れない場合は解像度から
-- 推定する（800x600級は167、PW3級は300）。
function Frame:_dpi(w, h)
    local dpi = nil
    local ok, v = pcall(function()
        if Screen.getDPI then return Screen:getDPI() end
        return nil
    end)
    if ok then dpi = tonumber(v) end
    if not dpi or dpi <= 0 then
        local ok2, v2 = pcall(function()
            return Screen.dpi or Device.dpi
        end)
        if ok2 then dpi = tonumber(v2) end
    end
    if not dpi or dpi <= 0 then
        dpi = DeviceLogic.estimate_dpi(w, h)
    end
    return dpi
end

-- 軽量モード設定（"auto"／"on"／"off"。不明値は"auto"）。
function Frame:_light_setting()
    local setting = self.settings
        and self.settings:get("light_mode")
    if setting == "on" or setting == "off" then
        return setting
    end
    return "auto"
end

-- 軽量モードが現在有効かどうか。手動設定が自動判定に優先する。
function Frame:_light_mode(w, h)
    if not w or not h then
        w, h = self:_screen_size()
    end
    return DeviceLogic.light_mode(self:_light_setting(),
        w, h, self:_device_model())
end

function Frame:_layout()
    local w, h = self:_screen_size()
    local scale = DeviceLogic.layout_scale(w, h)
    local dpi = self:_dpi(w, h)
    -- フォント補正はレイアウト倍率とは分離し、DPIだけで決める。
    font_factor = DeviceLogic.font_factor(dpi)
    local header_h = math.floor(96 * scale)
    local bar_h = math.floor(72 * scale)
    local panel_w = math.floor(360 * scale)
    -- 北表示「N」を外周リングの外側余白へ置くため、円盤は
    -- 上下に余白を残して少し小さくし、中心を下へ寄せる。
    -- 背景キャッシュのキーはサイズを含むため、旧サイズの
    -- 背景は自動で作り直される（地図の階調自体は不変）。
    local radar_size = math.min(w - panel_w, h - header_h - bar_h)
        - math.floor(64 * scale)
    return {
        w = w, h = h, scale = scale,
        dpi = dpi, font_factor = font_factor,
        light = self:_light_mode(w, h),
        header_h = header_h, bar_h = bar_h,
        content_h = h - bar_h,
        margin = math.floor(36 * scale),
        panel_w = panel_w,
        radar_cx = math.floor((w - panel_w) / 2),
        radar_cy = header_h
            + math.floor((h - header_h - bar_h) / 2)
            + math.floor(12 * scale),
        radar_r = math.floor(radar_size / 2),
    }
end

--------------------------------------------------------------------------
-- プロファイルの永続化
--------------------------------------------------------------------------

function Frame:_profiles_path()
    return data_dir() .. "/profiles.json"
end

function Frame:_load_profiles()
    ensure_dir(data_dir())
    local text = read_file(self:_profiles_path())
    self.profiles_corrupt = false
    if not text then
        self.profile_state = Profiles.empty_state()
        return
    end
    local state, err = Profiles.decode_state(text)
    if not state then
        logger.warn("adsbradar: profiles.json corrupt:", err)
        self.profile_state = Profiles.empty_state()
        self.profiles_corrupt = true
        return
    end
    self.profile_state = state
end

function Frame:_save_profiles()
    ensure_dir(data_dir())
    if self.profiles_corrupt then
        -- 破損ファイルを黙って上書きしない（仕様書3.3）：
        -- 明示的なユーザー保存時にのみ、まず退避する。
        local backup = self:_profiles_path()
            .. ".corrupt-" .. os.time()
        os.rename(self:_profiles_path(), backup)
        self.profiles_corrupt = false
        self:_set_notice("壊れた profiles.json を退避した: " .. backup)
    end
    write_file_atomic(self:_profiles_path(),
        Profiles.encode_state(self.profile_state))
end

function Frame:_current_profile()
    local p = Profiles.find(self.profile_state,
        self.profile_state.current_id)
    if not p then
        p = Profiles.all(self.profile_state)[1]
        self.profile_state.current_id = p.id
    end
    return p
end

--------------------------------------------------------------------------
-- 空港・滑走路データ（利用者が配置したairports_jp.json、仕様書4.6）
--------------------------------------------------------------------------

function Frame:_airports_path()
    return data_dir() .. "/airports_jp.json"
end

-- 空港JSONの探索先。正規の配置先を最優先とし、置き場所を
-- 間違えた場合にも拾えるよう、プラグインフォルダ内、
-- koreader直下、settings直下も探す（2026-12-19実機報告）。
-- 正規フォルダ内のファイル名の揺れ（Windowsで拡張子が隠れて
-- 付く.txtや二重拡張子、airports.json）も拾い、読めた場合は
-- 配置場所として状態表示に含める。正規名への改名を促すため
-- canonicalにはしない。
function Frame:_airports_candidates()
    local base = DataStorage:getFullDataDir()
    local canonical = self:_airports_path()
    return {
        { path = canonical,
            label = "正規の配置先", canonical = true },
        { path = canonical .. ".txt",
            label = "正規フォルダ内（.txt付き）" },
        { path = canonical .. ".json",
            label = "正規フォルダ内（二重拡張子）" },
        { path = data_dir() .. "/airports.json",
            label = "正規フォルダ内（airports.json）" },
        { path = plugin_dir() .. "/airports_jp.json",
            label = "プラグインフォルダ内" },
        { path = base .. "/airports_jp.json",
            label = "koreader直下" },
        { path = base .. "/settings/airports_jp.json",
            label = "settings直下" },
    }
end

-- 空港データ読み込みの診断記録。未配置・破損の切り分けを
-- 本人の目視確認に頼らないため、探索先ごとの有無と容量、
-- 正規フォルダ内の実ファイル一覧をairports_diag.txtへ残す。
-- 個人情報は含めない。書き込み失敗は無視する。
function Frame:_write_airports_diag(lines)
    local dir = data_dir()
    lines[#lines + 1] = ""
    lines[#lines + 1] = "正規フォルダ内の実ファイル一覧: " .. dir
    local names = list_dir(dir)
    table.sort(names)
    if #names == 0 then
        lines[#lines + 1] = "  （空、またはフォルダが無い）"
    end
    for _, name in ipairs(names) do
        local size = file_size(dir .. "/" .. name)
        lines[#lines + 1] = string.format("  %s (%s)",
            name, size and (size .. " bytes") or "容量不明")
    end
    self.airports_diag_lines = lines
    pcall(write_file_atomic,
        dir .. "/airports_diag.txt",
        table.concat(lines, "\n") .. "\n")
end

-- 空港データを読み込む。未配置・破損ではオーバーレイを黙って
-- 無効にし、状態を設定画面と情報画面で示す。ファイルは
-- 上書きも削除もしない。読めた場所を記録し、正規でない
-- 場合は状態表示に含める。
function Frame:_load_airports()
    local found_corrupt = false
    local diag = {
        "adsbradar 空港データ読み込み診断 v" .. VERSION,
        "時刻: " .. os.date("%Y-%m-%d %H:%M:%S"),
        "期待配置先: " .. self:_airports_path(),
        "探索先:",
    }
    for _, candidate in ipairs(self:_airports_candidates()) do
        local size = file_size(candidate.path)
        local text = read_file(candidate.path)
        if text then
            local decoded = Profiles.json_decode(text)
            local data, err = Airports.parse(decoded)
            if data then
                diag[#diag + 1] = string.format(
                    "  [読込成功] %s (%s bytes) %s",
                    candidate.path, tostring(size),
                    candidate.label)
                diag[#diag + 1] = string.format(
                    "結果: ready（%d件）", #data.airports)
                self.airports = data
                self.airports_state = "ready"
                self.airports_source = candidate.label
                self.airports_source_canonical =
                    candidate.canonical or false
                self.airports_found_path = candidate.path
                self:_write_airports_diag(diag)
                return
            end
            diag[#diag + 1] = string.format(
                "  [破損] %s (%s bytes): %s",
                candidate.path, tostring(size),
                tostring(err))
            logger.warn("adsbradar: airports_jp.json corrupt:",
                candidate.path, err)
            found_corrupt = true
        else
            diag[#diag + 1] = string.format(
                "  [無し] %s (%s)", candidate.path,
                size and (size .. " bytesあるが読めない")
                    or "ファイルが無い")
        end
    end
    self.airports = nil
    self.airports_source = nil
    self.airports_source_canonical = false
    self.airports_found_path = nil
    self.airports_state = found_corrupt and "corrupt" or "missing"
    diag[#diag + 1] = "結果: " .. self.airports_state
    self:_write_airports_diag(diag)
end

-- 設定画面の状態行に出す文言。未配置時は期待する配置先の
-- フルパスを示し、配置場所を照合できるようにする。
function Frame:_airports_status_text()
    if self.airports_state == "ready" and self.airports then
        local generated = self.airports.meta.generated_at
        local text = string.format("%d件%s",
            #self.airports.airports,
            generated and ("（" .. generated .. "生成）") or "")
        if not self.airports_source_canonical
                and self.airports_source then
            text = text .. "（配置場所: "
                .. self.airports_source .. "）"
        end
        return text
    elseif self.airports_state == "corrupt" then
        return "破損（読み込めない）"
    end
    return "未配置（期待: " .. self:_airports_path() .. "）"
end

function Frame:_select_profile(id, go_radar)
    local p = Profiles.find(self.profile_state, id)
    if not p then return end
    self:_cancel_route_query(false)
    self.profile_state.current_id = id
    self:_save_profiles()
    self.range_km = p.default_range_km
    self.selected_hex = nil
    self.aircraft = {}
    self.fetched_at = nil
    self.failures = 0
    self.generation = self.generation + 1
    if go_radar then
        self.screen_id = "radar"
    end
    self:_ensure_background()
    UIManager:setDirty(self, "full")
    self:_schedule(0.3, function() self:_fetch_now() end)
end

--------------------------------------------------------------------------
-- 電源／スリープ抑止（astroframe方式。閉じるときに復元する）
--------------------------------------------------------------------------

function Frame:_power_mode()
    local mode = self.settings:get("power_mode")
    if mode ~= "auto" then return mode end
    local _, charging = battery_info()
    return charging and "mains" or "battery"
end

-- 取得間隔。軽量モードでは設定値によらず下限を上げる
-- （常時給電30秒、電池60秒）。「更新」ボタン等の手動取得は
-- この制限を受けない。
function Frame:_interval()
    local mode = self:_power_mode()
    local setting = mode == "mains"
        and (self.settings:get("interval_mains") or 20)
        or (self.settings:get("interval_battery") or 60)
    return DeviceLogic.polling_interval(setting, mode,
        self:_light_mode())
end

function Frame:_start_keep_awake()
    if self._keep_awake then return end
    self._prev_pause_auto_suspend = PluginShare.pause_auto_suspend
    self._prev_keepalive = PluginShare.keepalive
    PluginShare.pause_auto_suspend = true
    PluginShare.keepalive = true
    self._ss_cleared = false
    if Device:isKindle() then
        os.execute(
            "lipc-set-prop com.lab126.powerd preventScreenSaver 1")
    end
    self._keep_awake = true
end

function Frame:_stop_keep_awake()
    if not self._keep_awake then
        -- preventScreenSaverを一度だけ解除する：前回の実行で
        -- 設定されたままの可能性があるためである。毎ティックではない。
        if Device:isKindle() and not self._ss_cleared then
            self._ss_cleared = true
            os.execute(
                "lipc-set-prop com.lab126.powerd preventScreenSaver 0")
        end
        return
    end
    self._keep_awake = false
    PluginShare.pause_auto_suspend = self._prev_pause_auto_suspend
    PluginShare.keepalive = self._prev_keepalive
    if Device:isKindle() then
        os.execute(
            "lipc-set-prop com.lab126.powerd preventScreenSaver 0")
    end
end

-- スリープ抑止は、レーダーが開いている間の常時給電モードでのみ行う。
function Frame:_sync_keep_awake()
    if self:_power_mode() == "mains" then
        self:_start_keep_awake()
    else
        self:_stop_keep_awake()
    end
end

--------------------------------------------------------------------------
-- タイマー
--------------------------------------------------------------------------

function Frame:_schedule(delay, fn)
    local task
    task = function()
        self.timers[task] = nil
        if not self.closed then
            fn()
        end
    end
    self.timers[task] = true
    UIManager:scheduleIn(delay, task)
    return task
end

function Frame:_cancel_timers()
    for task in pairs(self.timers) do
        UIManager:unschedule(task)
    end
    self.timers = {}
    self.notice_task = nil
end

-- 通知文の設定。一時的な通知（地図更新の完了、削除の完了など）は
-- 5秒で自動的に消える。レーダー画面に残り続けないためである
-- （2026-12-19実機確認）。persistent=trueの警告
-- （profiles.json破損）は消さない。一時通知が警告を上書きした
-- 場合は、期限切れのときに警告へ戻す。タイマーは_schedule経由
-- なので閉じるときに_cancel_timersで止まる。
function Frame:_set_notice(text, persistent)
    self.notice = text
    self.notice_seq = self.notice_seq + 1
    if self.notice_task then
        UIManager:unschedule(self.notice_task)
        self.timers[self.notice_task] = nil
        self.notice_task = nil
    end
    if persistent or not text then return end
    local seq = self.notice_seq
    self.notice_task = self:_schedule(NOTICE_SECONDS, function()
        self.notice_task = nil
        if self.notice_seq ~= seq then return end
        self.notice = self.profiles_corrupt
            and CORRUPT_NOTICE or nil
        UIManager:setDirty(self, "ui")
    end)
end

-- 5秒ティック：経過表示、電源モードの再評価、取得。
function Frame:_schedule_tick()
    self:_schedule(5, function()
        self:_sync_keep_awake()
        if self.screen_id == "radar"
                or self.screen_id == "flight"
                or self.screen_id == "airport" then
            UIManager:setDirty(self, "ui")
        end
        self:_schedule_tick()
    end)
end

function Frame:_schedule_poll(delay)
    if self.poll_task then
        UIManager:unschedule(self.poll_task)
        self.timers[self.poll_task] = nil
        self.poll_task = nil
    end
    self.poll_task = self:_schedule(delay, function()
        self.poll_task = nil
        self:_fetch_now()
    end)
end

--------------------------------------------------------------------------
-- レイヤー
--------------------------------------------------------------------------

-- 有効なレイヤー表示。設定はauto／on／offであり、autoは
-- 仕様書4.2の既定に従う（道路・鉄道は50km超でOFF、
-- 河川は50km以内でのみ表示）。
function Frame:_layers_effective(range_km)
    local function eff(key, auto_on)
        local v = self.settings:get(key)
        if v == "on" then return true end
        if v == "off" then return false end
        return auto_on
    end
    return {
        water = eff("layer_water", true),
        admin = eff("layer_admin", true),
        road = eff("layer_road", range_km <= 50),
        rail = eff("layer_rail", range_km <= 50),
        river = eff("layer_river", range_km <= 50),
    }
end

local function layer_signature(layers)
    return table.concat({
        layers.water and "W" or "-",
        layers.admin and "A" or "-",
        layers.road and "D" or "-",
        layers.rail and "L" or "-",
        layers.river and "R" or "-",
    })
end

--------------------------------------------------------------------------
-- タイルキャッシュ入出力
--------------------------------------------------------------------------

function Frame:_tiles_dir()
    return data_dir() .. "/tiles"
end

function Frame:_backgrounds_dir()
    return data_dir() .. "/backgrounds"
end

function Frame:_load_tile(z, x, y)
    local path = TileCache.tile_path(self:_tiles_dir(), z, x, y)
    local text = read_file(path)
    if not text then return nil end
    local features, meta = TileCache.decode(text)
    if not features then
        logger.warn("adsbradar: corrupt tile cache", path, meta)
        os.remove(path)
        return nil
    end
    return features, meta
end

function Frame:_tile_cached(z, x, y)
    local f = io.open(
        TileCache.tile_path(self:_tiles_dir(), z, x, y), "rb")
    if f then f:close() return true end
    return false
end

-- このプロファイルには、そのレンジのキャッシュ済みタイルがあるか。
function Frame:_profile_map_state(profile, range_km)
    local tiles = Projection.tiles_for_range(
        profile.lat, profile.lon, range_km)
    local have = 0
    for _, t in ipairs(tiles) do
        if self:_tile_cached(t.z, t.x, t.y) then
            have = have + 1
        end
    end
    return have, #tiles
end

--------------------------------------------------------------------------
-- 背景生成／キャッシュ
--------------------------------------------------------------------------

function Frame:_bg_key()
    local L = self:_layout()
    local layers = self:_layers_effective(self.range_km)
    if L.light then
        -- 軽量モードでは細部レイヤー（行政界・河川）を描かず、
        -- 生成を軽くする。設定値自体は変えないため、軽量を
        -- 切れば従来の表示へ戻る。キーにも軽量印を付け、
        -- 通常背景と取り違えない。
        layers.admin = false
        layers.river = false
    end
    return Background.key(self:_current_profile(), self.range_km,
        layer_signature(layers), L.radar_r * 2, L.light), L, layers
end

function Frame:_ensure_background()
    local key = self:_bg_key()
    if self.bg and self.bg.key == key then
        self.bg_state = "ready"
        return
    end
    self:_free_bg()
    self.bg_state = "generating"
    -- 同期描画の前に、プレースホルダーを描画させる。
    local gen = self.generation
    self:_schedule(0.3, function()
        if gen ~= self.generation then return end
        local ok, err = pcall(self._generate_background, self)
        if not ok then
            logger.warn("adsbradar: background failed:", err)
            self.bg_state = "missing"
        end
        UIManager:setDirty(self, "full")
    end)
end

function Frame:_free_bg()
    if self.bg and self.bg.bb and self.bg.bb.free then
        pcall(function() self.bg.bb:free() end)
    end
    self.bg = nil
end

function Frame:_generate_background()
    local key, L, layers = self:_bg_key()
    local profile = self:_current_profile()
    local size = L.radar_r * 2
    ensure_dir(self:_backgrounds_dir())
    local file = Background.file_name(key)
    local path = self:_backgrounds_dir() .. "/" .. file
    -- まず永続スパキャッシュを使う。
    local text = read_file(path)
    if text then
        local spans, meta = Background.decode(text)
        if spans and meta.key == key and meta.size == size then
            self.bg = { key = key, spans = spans, size = size }
            self:_bg_index_touch(file, key)
            self.bg_state = "ready"
            return
        end
        os.remove(path)
    end
    -- 共有タイルキャッシュから描画する。
    local tiles = Projection.tiles_for_range(
        profile.lat, profile.lon, self.range_km)
    local have_any = false
    local spans = {}
    local scale = L.scale
    local function to_screen(lat, lon)
        local x_km, y_km = Projection.forward(
            profile.lat, profile.lon, lat, lon)
        local px = size / 2 + x_km / self.range_km * (size / 2)
        local py = size / 2 - y_km / self.range_km * (size / 2)
        return px, py
    end
    -- クリップ補助：水平スパンとレーダー円盤の交わりを求める。
    local function add_span(y, x0, x1, gray4)
        y = math.floor(y)
        if y < 0 or y >= size then return end
        local dy = y - size / 2
        local dx_max = math.sqrt(math.max(0,
            (size / 2) ^ 2 - dy * dy))
        local lo = math.max(math.floor(x0), math.ceil(size / 2 - dx_max))
        local hi = math.min(math.floor(x1), math.floor(size / 2 + dx_max))
        if hi >= lo then
            spans[#spans + 1] = { y = y, x = lo, w = hi - lo + 1, g = gray4 }
        end
    end
    -- 描画順：水域塗り、行政界、河川、鉄道、道路、海岸線。
    local draw_order = {
        { layer = "WA", kind = "fill" },
        { layer = "AdmBdry", kind = "line", on = layers.admin,
          gray4 = Background.GRAY.admin, brush = 2 },
        { layer = "RvrCL", kind = "line", on = layers.river,
          gray4 = Background.GRAY.river, brush = 2 },
        { layer = "RailCL", kind = "line", on = layers.rail,
          gray4 = Background.GRAY.rail, brush = 2 },
        { layer = "RdCL", kind = "line", on = layers.road,
          gray4 = Background.GRAY.road, brush = 2 },
        { layer = "WA", kind = "coast", on = layers.water,
          gray4 = Background.GRAY.coast, brush = 3 },
    }
    -- 線の太さは画面比で縮める（PW3では従来どおり。
    -- 小さい画面で線だけ相対的に太くならないようにする）。
    local function brush_for(pass)
        local brush = pass.brush or 2
        if scale < 1 then
            return math.max(1,
                math.floor(brush * scale + 0.5))
        end
        return brush
    end
    -- 全タイルを一度に読み込む。
    local loaded = {}
    for _, t in ipairs(tiles) do
        local features = self:_load_tile(t.z, t.x, t.y)
        if features then
            have_any = true
            loaded[#loaded + 1] = { tile = t, features = features }
        end
    end
    if not have_any then
        self.bg = nil
        self.bg_state = "missing"
        return
    end
    for _, pass in ipairs(draw_order) do
        if pass.kind == "fill" and not layers.water then
            -- 読み飛ばす
        elseif pass.on == false then
            -- 読み飛ばす
        else
            for _, entry in ipairs(loaded) do
                local t = entry.tile
                for _, f in ipairs(entry.features) do
                    if f.layer == pass.layer then
                        local screen_paths = {}
                        for _, path in ipairs(f.paths) do
                            local pts = {}
                            for i = 1, #path.pts, 2 do
                                local fx = t.x + path.pts[i] / 4096
                                local fy = t.y
                                    + path.pts[i + 1] / 4096
                                local lat, lon = Projection
                                    .tile_fraction_to_lonlat(
                                        fx, fy, t.z)
                                local px, py = to_screen(lat, lon)
                                pts[#pts + 1] = px
                                pts[#pts + 1] = py
                            end
                            if L.light and #pts >= 6 then
                                -- 軽量モードでは画面座標で
                                -- さらに簡略化し、スパン生成の
                                -- 線分数を減らす。共有タイル
                                -- キャッシュ自体は変えない。
                                pts = Projection.simplify(pts,
                                    DeviceLogic
                                        .LIGHT_BG_SIMPLIFY_TOL_PX)
                            end
                            screen_paths[#screen_paths + 1] = {
                                closed = path.closed, pts = pts,
                            }
                        end
                        if pass.kind == "fill" then
                            self:_fill_polygon_spans(screen_paths,
                                add_span,
                                Background.GRAY.water_fill)
                        elseif pass.kind == "coast" then
                            if f.vt_code >= 5100
                                    and f.vt_code < 5200 then
                                for _, sp in ipairs(screen_paths) do
                                    self:_line_spans(sp.pts, sp.closed,
                                        brush_for(pass), pass.gray4,
                                        add_span)
                                end
                            end
                        else
                            for _, sp in ipairs(screen_paths) do
                                self:_line_spans(sp.pts, sp.closed,
                                    brush_for(pass), pass.gray4,
                                    add_span)
                            end
                        end
                    end
                end
            end
        end
    end
    spans = Background.merge_spans(spans)
    self.bg = { key = key, spans = spans, size = size }
    self.bg_state = "ready"
    -- 永続化する（容量上限付き。大きすぎる背景はメモリ内にとどまる）。
    local encoded = Background.encode(key, size, spans, os.time())
    if #encoded <= Background.MAX_FILE_BYTES then
        if write_file_atomic(path, encoded) then
            self:_bg_index_touch(file, key)
        end
    end
end

-- 走査線の偶奇規則によるポリゴン塗りをスパンへ変換する。地物の
-- 全リングをまとめて処理し、穴が塗られないようにする。
function Frame:_fill_polygon_spans(screen_paths, add_span, gray4)
    local min_y, max_y = math.huge, -math.huge
    for _, sp in ipairs(screen_paths) do
        for i = 2, #sp.pts, 2 do
            if sp.pts[i] < min_y then min_y = sp.pts[i] end
            if sp.pts[i] > max_y then max_y = sp.pts[i] end
        end
    end
    if min_y == math.huge then return end
    for y = math.floor(min_y), math.floor(max_y) do
        local nodes = {}
        for _, sp in ipairs(screen_paths) do
            local pts = sp.pts
            local n = #pts / 2
            if n >= 3 then
                local j = n
                for i = 1, n do
                    local xi, yi = pts[i * 2 - 1], pts[i * 2]
                    local xj, yj = pts[j * 2 - 1], pts[j * 2]
                    if (yi < y and yj >= y)
                            or (yj < y and yi >= y) then
                        nodes[#nodes + 1] = xi
                            + (y - yi) / (yj - yi) * (xj - xi)
                    end
                    j = i
                end
            end
        end
        table.sort(nodes)
        for i = 1, #nodes - 1, 2 do
            add_span(y, nodes[i], nodes[i + 1], gray4)
        end
    end
end

function Frame:_line_spans(pts, closed, brush, gray4, add_span)
    local n = #pts / 2
    if n < 2 then return end
    local segments = closed and n or n - 1
    for s = 1, segments do
        local i2 = s % n + 1
        local x1 = math.floor(pts[s * 2 - 1] + 0.5)
        local y1 = math.floor(pts[s * 2] + 0.5)
        local x2 = math.floor(pts[i2 * 2 - 1] + 0.5)
        local y2 = math.floor(pts[i2 * 2] + 0.5)
        -- スパンへのBresenham描画（ここではbbを使わない）。
        local dx = math.abs(x2 - x1)
        local dy = -math.abs(y2 - y1)
        local sx = x1 < x2 and 1 or -1
        local sy = y1 < y2 and 1 or -1
        local err = dx + dy
        local x, y = x1, y1
        local half = math.floor(brush / 2)
        while true do
            for b = 0, brush - 1 do
                add_span(y - half + b, x - half, x - half + brush - 1,
                    gray4)
            end
            if x == x2 and y == y2 then break end
            local e2 = 2 * err
            if e2 >= dy then err = err + dy; x = x + sx end
            if e2 <= dx then err = err + dx; y = y + sy end
        end
    end
end

function Frame:_bg_index_touch(file, key)
    local index_path = self:_backgrounds_dir() .. "/index.txt"
    local entries = Background.index_decode(read_file(index_path))
    local pruned, evicted = Background.index_touch(
        entries, file, key, os.time())
    for _, e in ipairs(evicted) do
        os.remove(self:_backgrounds_dir() .. "/" .. e.file)
    end
    write_file_atomic(index_path, Background.index_encode(pruned))
end

function Frame:_invalidate_backgrounds()
    self:_free_bg()
    self.bg_state = "none"
    local dir = self:_backgrounds_dir()
    os.execute("rm -f '" .. dir:gsub("'", "'\\''") .. "'/*.adbg '"
        .. dir:gsub("'", "'\\''") .. "/index.txt'")
end

-- 変わったタイルに影響される背景キャッシュだけを削除する。
-- 影響の無い背景（別空域・別レンジ）は再生成せず保持する。
function Frame:_invalidate_backgrounds_for_tiles(updated_keys)
    local index_path = self:_backgrounds_dir() .. "/index.txt"
    local entries = Background.index_decode(read_file(index_path))
    if #entries == 0 then
        -- 索引が無い場合は安全側に倒して全て無効化する。
        self:_invalidate_backgrounds()
        return
    end
    local kept = {}
    local current_removed = false
    for _, entry in ipairs(entries) do
        local parsed = Background.parse_key(entry.key)
        local affected = true
        if parsed then
            local profile = Profiles.find(
                self.profile_state, parsed.profile_id)
            if profile then
                affected = false
                local tiles = Projection.tiles_for_range(
                    profile.lat, profile.lon, parsed.range_km)
                for _, t in ipairs(tiles) do
                    if updated_keys[TileCache.tile_key(
                            t.z, t.x, t.y)] then
                        affected = true
                        break
                    end
                end
            end
        end
        if affected then
            os.remove(self:_backgrounds_dir() .. "/" .. entry.file)
            if self.bg and self.bg.key == entry.key then
                current_removed = true
            end
        else
            kept[#kept + 1] = entry
        end
    end
    write_file_atomic(index_path, Background.index_encode(kept))
    if current_removed then
        self:_free_bg()
        self.bg_state = "none"
    end
end

--------------------------------------------------------------------------
-- キャッシュ管理（Phase 3）：容量統計、容量上限、空域別削除
--------------------------------------------------------------------------

-- キャッシュ統計。設定画面の描画ごとに走査しないよう10秒保持する。
-- {tiles={count=,bytes=}, backgrounds={count=,bytes=},
--  per_profile={ [profile_id]={count=,bytes=,used=} }}
function Frame:_cache_stats()
    if self._cache_stats_cache
            and os.time() - self._cache_stats_cache.at <= 10 then
        return self._cache_stats_cache.stats
    end
    local stats = {
        tiles = { count = 0, bytes = 0 },
        backgrounds = { count = 0, bytes = 0 },
        per_profile = {},
    }
    for _, name in ipairs(list_dir(self:_tiles_dir())) do
        if name:match("%.adst$") then
            stats.tiles.count = stats.tiles.count + 1
            stats.tiles.bytes = stats.tiles.bytes
                + (file_size(self:_tiles_dir() .. "/" .. name) or 0)
        end
    end
    for _, name in ipairs(list_dir(self:_backgrounds_dir())) do
        if name:match("%.adbg$") then
            stats.backgrounds.count = stats.backgrounds.count + 1
            stats.backgrounds.bytes = stats.backgrounds.bytes
                + (file_size(
                    self:_backgrounds_dir() .. "/" .. name) or 0)
        end
    end
    local entries = Background.index_decode(read_file(
        self:_backgrounds_dir() .. "/index.txt"))
    for _, entry in ipairs(entries) do
        local parsed = Background.parse_key(entry.key)
        if parsed then
            local per = stats.per_profile[parsed.profile_id]
            if not per then
                per = { count = 0, bytes = 0, used = 0 }
                stats.per_profile[parsed.profile_id] = per
            end
            per.count = per.count + 1
            per.bytes = per.bytes + (file_size(
                self:_backgrounds_dir() .. "/" .. entry.file) or 0)
            if (entry.used or 0) > per.used then
                per.used = entry.used
            end
        end
    end
    self._cache_stats_cache = { at = os.time(), stats = stats }
    return stats
end

-- 共有タイルキャッシュの容量上限を適用する。protectは削除しない
-- ファイル名の集合。削除した枚数を返す。
function Frame:_enforce_tile_cap(protect)
    local entries = {}
    for _, name in ipairs(list_dir(self:_tiles_dir())) do
        if name:match("%.adst$") then
            local path = self:_tiles_dir() .. "/" .. name
            -- 取得時刻はヘッダーのfetched行から読む（先頭のみ）。
            local fetched = 0
            local f = io.open(path, "rb")
            if f then
                local head = f:read(256) or ""
                f:close()
                fetched = tonumber(
                    head:match("fetched: (%d+)")) or 0
            end
            entries[#entries + 1] = {
                name = name, bytes = file_size(path) or 0,
                fetched = fetched,
            }
        end
    end
    local evict = TileCache.plan_eviction(
        entries, self.tile_cap_bytes, protect)
    for _, name in ipairs(evict) do
        os.remove(self:_tiles_dir() .. "/" .. name)
    end
    if #evict > 0 then
        self._cache_stats_cache = nil
    end
    return #evict
end

-- 背景キャッシュ全削除（確認付き）。
function Frame:_confirm_delete_all_backgrounds()
    local dialog
    dialog = ConfirmBox:new{
        text = "背景キャッシュを全て削除する。"
            .. "共有タイルから再生成される。",
        ok_text = "削除する",
        cancel_text = "やめる",
        ok_callback = function()
            UIManager:close(dialog)
            self:_invalidate_backgrounds()
            self._cache_stats_cache = nil
            self:_set_notice("背景キャッシュを削除した。")
            UIManager:setDirty(self, "full")
        end,
        cancel_callback = function()
            UIManager:close(dialog)
        end,
    }
    UIManager:show(dialog)
end

-- 共有タイルキャッシュ全削除（確認付き）。
function Frame:_confirm_delete_tiles()
    local dialog
    dialog = ConfirmBox:new{
        text = "共有タイルキャッシュを全て削除する。"
            .. "背景も再生成が必要になる。",
        ok_text = "削除する",
        cancel_text = "やめる",
        ok_callback = function()
            UIManager:close(dialog)
            local dir = self:_tiles_dir()
            os.execute("rm -f '" .. dir:gsub("'", "'\\''")
                .. "'/*.adst")
            self:_invalidate_backgrounds()
            self._cache_stats_cache = nil
            self:_set_notice("タイルキャッシュを削除した。")
            UIManager:setDirty(self, "full")
        end,
        cancel_callback = function()
            UIManager:close(dialog)
        end,
    }
    UIManager:show(dialog)
end

-- 空域1件分の背景キャッシュ削除（確認付き）。
function Frame:_confirm_delete_profile_backgrounds(profile)
    local dialog
    dialog = ConfirmBox:new{
        text = "空域「" .. profile.name
            .. "」の背景キャッシュを削除する。"
            .. "共有タイルから再生成される。",
        ok_text = "削除する",
        cancel_text = "やめる",
        ok_callback = function()
            UIManager:close(dialog)
            local index_path = self:_backgrounds_dir()
                .. "/index.txt"
            local entries = Background.index_decode(
                read_file(index_path))
            local kept = {}
            for _, entry in ipairs(entries) do
                local parsed = Background.parse_key(entry.key)
                if parsed
                        and parsed.profile_id == profile.id then
                    os.remove(self:_backgrounds_dir()
                        .. "/" .. entry.file)
                    if self.bg and self.bg.key == entry.key then
                        self:_free_bg()
                        self.bg_state = "none"
                    end
                else
                    kept[#kept + 1] = entry
                end
            end
            write_file_atomic(index_path,
                Background.index_encode(kept))
            self._cache_stats_cache = nil
            self:_set_notice("背景キャッシュを削除した: "
                .. profile.name)
            if profile.id == self.profile_state.current_id then
                self:_ensure_background()
            end
            UIManager:setDirty(self, "full")
        end,
        cancel_callback = function()
            UIManager:close(dialog)
        end,
    }
    UIManager:show(dialog)
end

--------------------------------------------------------------------------
-- 地図更新（仕様書4.5）：タイル単位、進捗、キャンセル、ETag。
-- 各タイルは原子的に置換される。キャンセルや失敗では
-- 既存のキャッシュ済みタイルが保持される（更新済みタイルは更新されたままであり、
-- 各タイルが自己完結しているため安全である）。
--------------------------------------------------------------------------

function Frame:_map_update_targets(scope)
    local profiles
    if scope == "all" then
        profiles = Profiles.all(self.profile_state)
    else
        profiles = { self:_current_profile() }
    end
    local seen = {}
    local tiles = {}
    for _, p in ipairs(profiles) do
        local list = Projection.tiles_for_ranges(
            p.lat, p.lon, RANGES)
        for _, t in ipairs(list) do
            local key = TileCache.tile_key(t.z, t.x, t.y)
            if not seen[key] then
                seen[key] = true
                -- 進捗表示用に、最初に必要とした空域を付ける。
                t.profile_id = p.id
                t.profile_name = p.name
                tiles[#tiles + 1] = t
            end
        end
    end
    return tiles, profiles
end

function Frame:_confirm_map_update(scope)
    if self.map_update then
        UIManager:show(InfoMessage:new{
            text = "地図更新が実行中である。",
        })
        return
    end
    local tiles, profiles = self:_map_update_targets(scope)
    -- 概算は未取得タイルのみ。取得済みはETag差分確認だけで、
    -- 変更が無ければ本文を取得しない（304）。
    local est_bytes, uncached = TileCache.estimate_bytes(tiles,
        function(t) return self:_tile_cached(t.z, t.x, t.y) end)
    local dialog
    dialog = ConfirmBox:new{
        text = string.format(
            "地図を更新する。\n対象空域: %d件\n"
            .. "対象タイル: %d枚（未取得 %d枚、差分確認 %d枚）\n"
            .. "概算取得量: 約%.1f MB\n"
            .. "取得済みタイルはETagで差分確認し、"
            .. "変更が無ければ取得しない。",
            #profiles, #tiles, uncached, #tiles - uncached,
            est_bytes / 1048576),
        ok_text = "更新する",
        cancel_text = "やめる",
        ok_callback = function()
            UIManager:close(dialog)
            self:_start_map_update(tiles)
        end,
        cancel_callback = function()
            UIManager:close(dialog)
        end,
    }
    UIManager:show(dialog)
end

function Frame:_start_map_update(tiles)
    ensure_dir(self:_tiles_dir())
    self.map_update = {
        tiles = tiles, index = 0,
        downloaded_bytes = 0, failures = 0,
        updated = 0, unchanged = 0,
        updated_keys = {}, -- 実際に変わったタイル（背景無効化用）
        cancelled = false,
    }
    UIManager:setDirty(self, "full")
    self:_schedule(0.3, function() self:_map_update_step() end)
end

function Frame:_map_update_step()
    local mu = self.map_update
    if not mu then return end
    if mu.cancelled or mu.index >= #mu.tiles then
        -- 容量上限の適用：今回の対象タイルは守り、それ以外で
        -- 古いものから追い出す。
        local protect = {}
        for _, t in ipairs(mu.tiles) do
            protect[string.format("%d_%d_%d.adst",
                t.z, t.x, t.y)] = true
        end
        local evicted = self:_enforce_tile_cap(protect)
        local summary
        if mu.cancelled then
            summary = string.format(
                "地図更新を中止した。完了 %d／%d枚、失敗 %d件。"
                .. "旧キャッシュは保持されている。",
                mu.index, #mu.tiles, mu.failures)
        else
            summary = string.format(
                "地図更新が完了した。更新 %d枚、変更なし %d枚、"
                .. "失敗 %d件、取得 %.1f MB。",
                mu.updated, mu.unchanged, mu.failures,
                mu.downloaded_bytes / 1048576)
        end
        if evicted > 0 then
            summary = summary .. string.format(
                "容量上限のため古いタイル%d枚を削除した。",
                evicted)
        end
        self.map_update = nil
        self._cache_stats_cache = nil
        self:_set_notice(summary)
        if mu.updated > 0 then
            -- 変わったタイルに影響される背景だけを無効化する。
            -- 全て304（変更なし）なら背景はそのまま使う。
            self:_invalidate_backgrounds_for_tiles(mu.updated_keys)
            self:_ensure_background()
        end
        UIManager:setDirty(self, "full")
        return
    end
    mu.index = mu.index + 1
    local t = mu.tiles[mu.index]
    local ok, err = pcall(self._map_update_tile, self, t, mu)
    if not ok then
        logger.warn("adsbradar: tile update failed:",
            t.z, t.x, t.y, err)
        mu.failures = mu.failures + 1
    end
    UIManager:setDirty(self, "ui")
    -- UI（とキャンセル）の応答性を保つため、1ティックに1タイル処理する。
    self:_schedule(0.05, function() self:_map_update_step() end)
end

function Frame:_map_update_tile(t, mu)
    local _, meta = self:_load_tile(t.z, t.x, t.y)
    local headers = nil
    if meta and meta.etag then
        headers = { ["If-None-Match"] = meta.etag }
    end
    local url = string.format(
        "https://cyberjapandata.gsi.go.jp/xyz/"
        .. "optimal_bvmap-v1/%d/%d/%d.pbf", t.z, t.x, t.y)
    local body, code, resp_headers = https_get(url, headers, 20)
    if code == 304 then
        mu.unchanged = mu.unchanged + 1
        return
    end
    if not body or code ~= 200 then
        mu.failures = mu.failures + 1
        return
    end
    mu.downloaded_bytes = mu.downloaded_bytes + #body
    local layers = MVT.decode(body, TileCache.WANTED_LAYERS)
    local features = TileCache.extract(layers,
        Projection.tolerance_for_zoom(t.z), Projection.simplify)
    local etag = resp_headers
        and (resp_headers.etag or resp_headers.ETag)
    local encoded = TileCache.encode(features, etag, os.time())
    local path = TileCache.tile_path(self:_tiles_dir(), t.z, t.x, t.y)
    if write_file_atomic(path, encoded) then
        mu.updated = mu.updated + 1
        mu.updated_keys[TileCache.tile_key(t.z, t.x, t.y)] = true
    else
        mu.failures = mu.failures + 1
    end
end

function Frame:_verify_tile_cache()
    local dir = self:_tiles_dir()
    local ok_count, bad_count = 0, 0
    for _, name in ipairs(list_dir(dir)) do
        if name:match("%.adst$") then
            local text = read_file(dir .. "/" .. name)
            local features = text and TileCache.decode(text)
            if features then
                ok_count = ok_count + 1
            else
                bad_count = bad_count + 1
                os.remove(dir .. "/" .. name)
            end
        end
    end
    self._cache_stats_cache = nil
    self:_set_notice(string.format(
        "キャッシュ検証: 正常 %d件、破損 %d件（削除済み）。",
        ok_count, bad_count))
    UIManager:setDirty(self, "full")
end

--------------------------------------------------------------------------
-- 自己更新（GitHub Releases、Phase 3。astroframe方式）
--
-- releases/latestを確認し、新しい版があれば確認ダイアログを
-- 出してからzipアセットをダウンロードする。展開と版確認が
-- 成功するまで現在のプラグインには触れず、入れ替えは
-- ディレクトリのrenameではなくコピーで行い、旧版を
-- プラグインフォルダ名に.bakを付けた隣のフォルダへ退避する
-- （KindleのFAT上ではディレクトリのrenameが失敗したため。
-- 2026-12-19実機）。対象フォルダは標準パスを仮定せず、
-- 実行中コードの場所から導出する（同日実機で、標準パスに
-- 無い配置のため退避に失敗した）。
-- 上書き途中で失敗した場合は退避から書き戻す。
-- 設定・プロファイル・
-- キャッシュ・空港データはプラグインフォルダ外にあるため残る。
-- ダウンロードは同期リクエストであり、実行中の中止はできない
-- （開始前の確認と、入れ替え前の閉鎖確認で代替する）。
--------------------------------------------------------------------------

function Frame:_check_update()
    if self.update_busy then return end
    if not network_connected() then
        UIManager:show(InfoMessage:new{
            text = "オフラインのためアップデートを確認できない。",
        })
        return
    end
    self.update_busy = true
    UIManager:show(InfoMessage:new{
        text = "アップデートを確認しています…",
        timeout = 2,
    })
    -- 同期リクエストの前にメッセージを描画させる。
    self:_schedule(0.5, function()
        local ok, err = pcall(self._check_update_now, self)
        self.update_busy = false
        if not ok then
            logger.warn("adsbradar: update check failed:", err)
            UIManager:show(InfoMessage:new{
                text = "アップデート確認に失敗した。\n"
                    .. tostring(err),
            })
        end
    end)
end

function Frame:_check_update_now()
    local body, code, err = https_get(Update.LATEST_URL, {
        ["Accept"] = "application/vnd.github+json",
    }, 20)
    if code == 404 then
        UIManager:show(InfoMessage:new{
            text = "リリースがまだないため、"
                .. "アップデートはない。\n（現在 v"
                .. VERSION .. "）",
        })
        return
    end
    if not body or code ~= 200 then
        UIManager:show(InfoMessage:new{
            text = "アップデート確認に失敗した。\n"
                .. tostring(err or ("HTTP " .. tostring(code)))
                .. "\n（Wi-Fi接続を確認すること）",
        })
        return
    end
    local decoded = Profiles.json_decode(body)
    local release = Update.parse_release(decoded)
    if not release then
        UIManager:show(InfoMessage:new{
            text = "リリース情報を読み取れなかった。",
        })
        return
    end
    if not Update.is_newer(release.tag, VERSION) then
        UIManager:show(InfoMessage:new{
            text = string.format(
                "最新版である（現在 v%s、最新 %s）。",
                VERSION, release.tag),
        })
        return
    end
    if not release.asset_url then
        UIManager:show(InfoMessage:new{
            text = string.format(
                "新しいバージョン %s があるが、"
                .. "ダウンロード可能なアセットが無い。",
                release.tag),
        })
        return
    end
    local notes = Update.summarize_notes(release.notes)
    local dialog
    dialog = ConfirmBox:new{
        text = string.format(
            "新しいバージョン %s がある（現在 v%s）。\n%s%s"
            .. "ダウンロードして更新するか？\n"
            .. "更新後はKOReaderの再起動が必要である。"
            .. "設定とキャッシュは残る。",
            release.tag, VERSION,
            notes and (notes .. "\n") or "",
            release.asset_size
                and string.format("取得量: %s\n",
                    fmt_bytes(release.asset_size)) or ""),
        ok_text = "更新する",
        cancel_text = "やめる",
        ok_callback = function()
            UIManager:close(dialog)
            self:_apply_update(release)
        end,
        cancel_callback = function()
            UIManager:close(dialog)
        end,
    }
    UIManager:show(dialog)
end

function Frame:_apply_update(release)
    if self.update_busy then return end
    self.update_busy = true
    UIManager:show(InfoMessage:new{
        text = "ダウンロードしています…",
        timeout = 2,
    })
    self:_schedule(0.5, function()
        local ok, err = pcall(self._apply_update_now, self, release)
        self.update_busy = false
        if not ok then
            logger.warn("adsbradar: update failed:", err)
            UIManager:show(InfoMessage:new{
                text = "アップデートに失敗した。\n"
                    .. tostring(err)
                    .. "\n現在の版はそのままである。",
            })
        end
    end)
end

function Frame:_apply_update_now(release)
    local base = DataStorage:getFullDataDir()
    local zip_path = base .. "/adsbradar_update.zip"
    local tmp_dir = base .. "/adsbradar_update_tmp"
    local target_dir = plugin_dir()
    local backup_dir = target_dir .. ".bak"
    local backup_name = backup_dir:match("([^/]+)$")
        or backup_dir
    local function fail(message, note)
        logger.warn("adsbradar: update failed:", message)
        UIManager:show(InfoMessage:new{
            text = "アップデートに失敗した。\n" .. message
                .. "\n" .. (note
                    or "現在の版はそのままである。"),
        })
    end
    local function quote(path)
        return "'" .. path:gsub("'", "'\\''") .. "'"
    end
    -- シェルコマンドを実行し、成否と終了ステータスの説明を返す。
    -- LuaJIT（Lua 5.1系）のos.executeはステータス数値を返し、
    -- Lua 5.2以降は true／nil と終了コードを返すため両方を受ける。
    local function shell(cmd)
        local a, b, c = os.execute(cmd)
        if a == true then
            return true, "0"
        end
        if type(a) == "number" then
            if a == 0 then
                return true, "0"
            end
            local exit_code = math.floor(a / 256)
            if exit_code > 0 and a % 256 == 0 then
                return false, string.format(
                    "終了コード%d（生ステータス%d）",
                    exit_code, a)
            end
            return false, "ステータス" .. tostring(a)
        end
        return false, "終了コード" .. tostring(c or b or a)
    end
    local function is_dir(path)
        local ok = shell("test -d " .. quote(path))
        return ok
    end
    -- src直下の中身をdstへコピーする。ディレクトリのrenameは
    -- KindleのFATファイルシステムで失敗した実績があるため
    -- （2026-12-19実機、v0.3.0→v0.3.1）、入れ替えはすべて
    -- コピーで行う。一括コピーが失敗した場合はファイル単位の
    -- コピーへ落とす。
    local copy_contents
    copy_contents = function(src, dst)
        local ok, status = shell(string.format(
            "cp -rf %s %s",
            quote(src .. "/."), quote(dst .. "/")))
        if ok then
            return true, nil
        end
        local detail = "一括コピー: " .. status
        local mkdir_ok, mkdir_status = shell(
            "mkdir -p " .. quote(dst))
        if not mkdir_ok then
            return false, detail .. "／mkdir: " .. mkdir_status
        end
        local failures = {}
        for _, name in ipairs(list_dir(src)) do
            local from = src .. "/" .. name
            local to = dst .. "/" .. name
            if is_dir(from) then
                local sub_ok, sub_detail =
                    copy_contents(from, to)
                if not sub_ok then
                    failures[#failures + 1] =
                        name .. "（" .. tostring(sub_detail)
                        .. "）"
                end
            else
                local cp_ok, cp_status = shell(string.format(
                    "cp -f %s %s", quote(from), quote(to)))
                if not cp_ok then
                    failures[#failures + 1] =
                        name .. "（" .. cp_status .. "）"
                end
            end
        end
        if #failures > 0 then
            return false, detail .. "／個別コピー失敗: "
                .. table.concat(failures, "、")
        end
        return true, nil
    end
    -- dst直下にあってsrc直下に無い.luaファイルを消す。
    -- 旧版にだけあったモジュールが残って読み込まれるのを防ぐ。
    -- .lua以外は利用者のファイルの可能性があるため触れない。
    local function remove_stale_lua(src, dst)
        local keep = {}
        for _, name in ipairs(list_dir(src)) do
            keep[name] = true
        end
        for _, name in ipairs(list_dir(dst)) do
            if not keep[name] and name:match("%.lua$") then
                local ok, err = os.remove(dst .. "/" .. name)
                if not ok then
                    logger.warn(
                        "adsbradar: stale file not removed:",
                        dst .. "/" .. name, err)
                end
            end
        end
    end
    local function meta_version(dir)
        local text = read_file(dir .. "/_meta.lua")
        if not text then return nil end
        return text:match('version%s*=%s*"([^"]+)"')
    end
    -- ダウンロード前に、入れ替え先が実在することを確認する。
    -- 配置先を取り違えたまま取得と展開まで進んで失敗するのを
    -- 防ぎ、探したパスを示して止める。
    if not read_file(target_dir .. "/main.lua") then
        fail("プラグインフォルダが見つからないため、"
            .. "アップデートできない。\n探した場所: "
            .. target_dir
            .. "\n手動で上書き配置すること。")
        return
    end
    -- ダウンロードと容量確認。ここまでは現在の版に触れない。
    local body, code, err = https_get(release.asset_url, nil, 60)
    if not body or code ~= 200 then
        fail("ダウンロード失敗: "
            .. tostring(err or ("HTTP " .. tostring(code))))
        return
    end
    if release.asset_size and #body ~= release.asset_size then
        fail(string.format(
            "ダウンロード容量が一致しない（%d／%dバイト）。",
            #body, release.asset_size))
        return
    end
    if self.closed then
        fail("閉じられたため中止した。")
        return
    end
    local file = io.open(zip_path, "wb")
    if not file then
        fail("保存先を開けない。")
        return
    end
    file:write(body)
    file:close()
    -- 一時領域へ展開する（astroframeと同じくunzipコマンドを使う）。
    -- FAT上では権限まわりの警告でunzipが非ゼロ終了しても
    -- 展開自体は成功することがあるため、成否は展開結果の
    -- 実在で判定し、終了ステータスは記録と失敗表示に使う。
    local prep_ok, prep_status = shell(string.format(
        "rm -rf %s && mkdir -p %s",
        quote(tmp_dir), quote(tmp_dir)))
    if not prep_ok then
        fail("一時領域を用意できない（" .. prep_status
            .. "）。")
        return
    end
    local unzip_ok, unzip_status = shell(string.format(
        "unzip -o -q %s -d %s",
        quote(zip_path), quote(tmp_dir)))
    if not unzip_ok then
        logger.warn("adsbradar: unzip nonzero status:",
            unzip_status)
    end
    -- adsbradar.kopluginを探す：アセット形式では直下、
    -- ソースzipball形式では一段下にある。
    local found = nil
    local candidates = { tmp_dir .. "/adsbradar.koplugin" }
    for _, name in ipairs(list_dir(tmp_dir)) do
        candidates[#candidates + 1] =
            tmp_dir .. "/" .. name .. "/adsbradar.koplugin"
    end
    for _, candidate in ipairs(candidates) do
        local f = io.open(candidate .. "/main.lua", "rb")
        if f then
            f:close()
            found = candidate
            break
        end
    end
    if not found then
        fail("展開できなかった（unzip: " .. unzip_status
            .. "）。")
        return
    end
    -- 展開した版が実際に新しいことを確認してから入れ替える。
    local new_version = meta_version(found)
    if not new_version
            or not Update.is_newer(new_version, VERSION) then
        fail("展開した版が新しくない。")
        return
    end
    if self.closed then
        fail("閉じられたため中止した。")
        return
    end
    local old_version = meta_version(target_dir) or VERSION
    -- 旧版をコピーで退避する。退避が確認できるまでは
    -- 現在のプラグインに触れない。
    shell("rm -rf " .. quote(backup_dir))
    local backup_ok, backup_status = shell(string.format(
        "cp -r %s %s", quote(target_dir), quote(backup_dir)))
    if not backup_ok then
        local mkdir_ok = shell("mkdir -p " .. quote(backup_dir))
        if mkdir_ok then
            local copy_ok, copy_detail =
                copy_contents(target_dir, backup_dir)
            if copy_ok then
                backup_ok = true
            else
                backup_status = backup_status .. "／"
                    .. tostring(copy_detail)
            end
        end
    end
    if not backup_ok
            or not read_file(backup_dir .. "/_meta.lua")
            or not read_file(backup_dir .. "/main.lua") then
        fail("現在のプラグインを退避できない（"
            .. tostring(backup_status) .. "）。")
        return
    end
    -- 上書き開始後の失敗では退避から書き戻す。
    local function rollback(reason)
        local copy_ok, copy_detail =
            copy_contents(backup_dir, target_dir)
        remove_stale_lua(backup_dir, target_dir)
        if copy_ok
                and meta_version(target_dir) == old_version
                and read_file(target_dir .. "/main.lua") then
            fail(reason)
        else
            fail(reason .. "／書き戻しにも失敗した（"
                .. tostring(copy_detail) .. "）。",
                "旧版は " .. backup_name .. " に残してある。"
                .. "手動で戻すこと。")
        end
    end
    -- 新版を現在のフォルダへ上書きコピーする。
    local apply_ok, apply_detail =
        copy_contents(found, target_dir)
    if not apply_ok then
        rollback("新しいプラグインを配置できない（"
            .. tostring(apply_detail) .. "）。")
        return
    end
    remove_stale_lua(found, target_dir)
    local main_text = read_file(target_dir .. "/main.lua")
    if meta_version(target_dir) ~= new_version
            or not main_text or #main_text == 0 then
        rollback("配置後の確認に失敗した（版: "
            .. tostring(meta_version(target_dir)) .. "）。")
        return
    end
    shell("rm -rf " .. quote(tmp_dir))
    os.remove(zip_path)
    UIManager:show(InfoMessage:new{
        text = string.format(
            "v%s へ更新した。\n"
            .. "KOReaderを再起動すると反映される。\n"
            .. "旧版は " .. backup_name .. " に残してある。",
            new_version),
    })
end

--------------------------------------------------------------------------
-- 航空機取得（仕様書第5章）
--------------------------------------------------------------------------

function Frame:_fetch_now()
    if self.closed or self.map_update then
        self:_schedule_poll(self:_interval())
        return
    end
    local capacity, charging = battery_info()
    if self:_power_mode() == "battery" and not charging
            and capacity and capacity < BATTERY_STOP_PERCENT then
        self.fetch_state = "battery_stop"
        UIManager:setDirty(self, "ui")
        self:_schedule_poll(300)
        return
    end
    if not network_connected() then
        self.fetch_state = "offline"
        UIManager:setDirty(self, "ui")
        self:_schedule_poll(self:_interval())
        return
    end
    self.fetch_state = "fetching"
    UIManager:setDirty(self, "ui")
    local gen = self.generation
    -- 同期リクエストの前に、取得中状態を描画させる。
    self:_schedule(0.5, function()
        if gen ~= self.generation then
            self:_fetch_now()
            return
        end
        local ok, err = pcall(self._fetch_blocking, self, gen)
        if not ok then
            logger.warn("adsbradar: fetch failed:", err)
            self:_fetch_failed(tostring(err))
        end
    end)
end

function Frame:_fetch_blocking(gen)
    local profile = self:_current_profile()
    local url = Adsb.build_url(profile.lat, profile.lon,
        self.range_km)
    local body, code, err = https_get(url, nil, 15)
    if gen ~= self.generation then
        return -- その間にプロファイル／レンジが変わったため破棄する
    end
    if not body or code ~= 200 then
        self:_fetch_failed(err or ("HTTP " .. tostring(code)),
            code)
        return
    end
    local ok_json, json = pcall(require, "json")
    if not ok_json or not json or not json.decode then
        self:_fetch_failed("json module unavailable")
        return
    end
    local ok, decoded = pcall(json.decode, body)
    if not ok or type(decoded) ~= "table" then
        self:_fetch_failed("response is not JSON")
        return
    end
    local interval = self:_interval()
    self.aircraft = Adsb.filter(decoded, function(lat, lon)
        local dist = Projection.distance_bearing(
            profile.lat, profile.lon, lat, lon)
        return dist
    end, {
        range_km = self.range_km,
        show_ground = self.settings:get("show_ground"),
        interval_s = interval,
    })
    -- 描画用の投影座標を付ける。
    for _, ac in ipairs(self.aircraft) do
        ac.x_km, ac.y_km = Projection.forward(
            profile.lat, profile.lon, ac.lat, ac.lon)
    end
    self.fetched_at = os.time()
    -- 受信履歴へ蓄積する（便詳細のスパークライン用、仕様書6.2）。
    for _, ac in ipairs(self.aircraft) do
        self.history:append(ac.hex, {
            t = self.fetched_at, alt_ft = ac.alt_ft,
            gs_kt = ac.gs_kt, lat = ac.lat, lon = ac.lon,
        })
        if ac.hex == self.selected_hex then
            self.detail_ac = ac
            self.detail_seen_at = self.fetched_at
        end
    end
    self.history:prune(self.fetched_at, self.selected_hex)
    self.fetch_state = "ok"
    self.fetch_error = nil
    self.failures = 0
    self.paint_count = self.paint_count + 1
    if self.screen_id == "radar"
            or self.screen_id == "flight" then
        -- 通常は部分更新とし、残像除去のため一定回数ごとに
        -- 全面更新する（仕様書第7章。通常30回ごと、
        -- 軽量モードでは60回ごと。部分更新は不変）。
        local period = DeviceLogic.full_refresh_period(
            self:_light_mode())
        UIManager:setDirty(self,
            self.paint_count % period == 0 and "full" or "ui")
    end
    self:_schedule_poll(interval)
end

function Frame:_fetch_failed(message, code)
    -- 前回結果を保持し、失敗と経過時間を表示する（仕様書5.2）。
    self.fetch_state = "failed"
    self.fetch_error = message
    self.failures = self.failures + 1
    local delay = Adsb.backoff_delay(self:_interval(), self.failures)
    if code == 429 then
        delay = math.max(delay, 60)
    end
    UIManager:setDirty(self, "ui")
    self:_schedule_poll(delay)
end

--------------------------------------------------------------------------
-- 描画
--------------------------------------------------------------------------

function Frame:paintTo(bb, x, y)
    local ok, err = pcall(function()
        local L = self:_layout()
        self.dimen.w, self.dimen.h = L.w, L.h
        self.buttons = {}
        bb:paintRect(0, 0, L.w, L.h, WHITE)
        if self.screen_id == "selector" then
            self:_paint_selector(bb, L)
        elseif self.screen_id == "profiles" then
            self:_paint_profiles(bb, L)
        elseif self.screen_id == "settings" then
            self:_paint_settings(bb, L)
        elseif self.screen_id == "cache" then
            self:_paint_cache(bb, L)
        elseif self.screen_id == "info" then
            self:_paint_info(bb, L)
        elseif self.screen_id == "flight" then
            self:_paint_flight(bb, L)
        elseif self.screen_id == "airport" then
            self:_paint_airport(bb, L)
        else
            self:_paint_radar(bb, L)
        end
        if self.map_update then
            self:_paint_map_progress(bb, L)
        end
        self:_paint_bottom_bar(bb, L)
    end)
    if not ok then
        logger.warn("adsbradar: paint failed:", err)
        pcall(function()
            local L = self:_layout()
            bb:paintRect(0, 0, L.w, L.h, WHITE)
            draw_text_centered(bb, "ADS-B Radar: 描画エラー",
                L.w / 2, math.floor(L.h / 2 - 80 * L.scale),
                math.floor(40 * L.scale), true, BLACK)
            draw_fit(bb, tostring(err), L.margin,
                math.floor(L.h / 2), L.w - 2 * L.margin,
                math.floor(26 * L.scale), false, BLACK)
            -- 閉じるボタンは描画エラーでも生き残らなければならない。
            self.buttons = {}
            self:_paint_bottom_bar(bb, L)
        end)
    end
end

function Frame:_add_button(rect, action)
    self.buttons[#self.buttons + 1] = { rect = rect, action = action }
end

function Frame:_draw_button(bb, L, rect, label, filled, action,
        font_size)
    bb:paintRect(rect.x, rect.y, rect.w, rect.h,
        filled and BLACK or WHITE)
    if not filled then
        bb:paintRect(rect.x, rect.y, rect.w, 2, BLACK)
        bb:paintRect(rect.x, rect.y + rect.h - 2, rect.w, 2, BLACK)
        bb:paintRect(rect.x, rect.y, 2, rect.h, BLACK)
        bb:paintRect(rect.x + rect.w - 2, rect.y, 2, rect.h, BLACK)
    end
    local size = font_size or math.floor(19 * L.scale)
    local label_fit = fit_text(label, size, true,
        rect.w - math.floor(16 * L.scale))
    local dimen = text_dimen(label_fit, size, true)
    -- 文字は四角の中央に置く（2026-12-19実機確認で上寄せを修正）。
    draw_text(bb, label_fit,
        rect.x + math.floor((rect.w - dimen.w) / 2),
        rect.y + math.floor((rect.h - dimen.h) / 2),
        size, true, filled and WHITE or BLACK)
    if action then
        self:_add_button(rect, action)
    end
end

-- 地図更新中の進捗バナー。タイルごとに再描画され、
-- 中止ボタンが常に押せる（2026-12-19実機確認）。
function Frame:_paint_map_progress(bb, L)
    local mu = self.map_update
    local scale = L.scale
    local h = math.floor(84 * scale)
    local y = L.content_h - h - math.floor(12 * scale)
    local x = L.margin
    local w = L.w - 2 * L.margin
    bb:paintRect(x, y, w, h, WHITE)
    bb:paintRect(x, y, w, 3, BLACK)
    bb:paintRect(x, y + h - 3, w, 3, BLACK)
    bb:paintRect(x, y, 3, h, BLACK)
    bb:paintRect(x + w - 3, y, 3, h, BLACK)
    local current = mu.tiles[math.min(mu.index + 1, #mu.tiles)]
    local text = string.format(
        "地図を更新中 %s %d／%d枚（取得 %.1f MB、失敗 %d件）",
        current and current.profile_name or "",
        mu.index, #mu.tiles,
        mu.downloaded_bytes / 1048576, mu.failures)
    draw_text(bb, text, x + math.floor(24 * scale),
        y + math.floor(22 * scale),
        math.floor(20 * scale), true, BLACK)
    local btn_w = math.floor(200 * scale)
    local btn_h = math.floor(56 * scale)
    self:_draw_button(bb, L, {
        x = x + w - btn_w - math.floor(16 * scale),
        y = y + math.floor((h - btn_h) / 2),
        w = btn_w, h = btn_h,
    }, "中止", false, function()
        mu.cancelled = true
        UIManager:setDirty(self, "full")
    end)
end

function Frame:_paint_bottom_bar(bb, L)
    local y = L.content_h
    bb:paintRect(0, y, L.w, 3, BLACK)
    local tabs = {
        { id = "radar", label = "レーダー" },
        { id = "flight", label = "便詳細" },
        { id = "airport", label = "空港" },
        { id = "settings", label = "設定" },
        { id = "close", label = "閉じる" },
    }
    local tab_w = math.floor(L.w / #tabs)
    for i, tab in ipairs(tabs) do
        local rect = {
            x = (i - 1) * tab_w, y = y,
            w = tab_w, h = L.bar_h,
        }
        local active = tab.id == self.screen_id
            or (tab.id == "settings"
                and (self.screen_id == "profiles"
                    or self.screen_id == "info"
                    or self.screen_id == "cache"
                    or self.screen_id == "selector"))
        self:_draw_button(bb, L, rect, tab.label, active,
            function() self:_on_tab(tab.id) end,
            math.floor(21 * L.scale))
    end
end

function Frame:_on_tab(id)
    if id == "close" then
        -- 誤タップ防止のため確認画面を挟む（2026-12-19実機確認）。
        local dialog
        dialog = ConfirmBox:new{
            text = "プラグインを閉じる。",
            ok_text = "閉じる",
            cancel_text = "やめる",
            ok_callback = function()
                UIManager:close(dialog)
                self:close()
            end,
            cancel_callback = function()
                UIManager:close(dialog)
            end,
        }
        UIManager:show(dialog)
        return
    end
    if id == "flight" then
        self:_cancel_airport_auto()
        self.airport_gen = self.airport_gen + 1
        self:_open_flight()
        return
    end
    if id == "airport" then
        self:_open_airport()
        return
    end
    -- 便詳細を離れる場合は照会を中止し、結果を捨てる。
    -- 空港タブを離れる場合は自動更新を止め、遅れた取得結果を捨てる。
    self:_cancel_route_query(false)
    self:_cancel_airport_auto()
    self.airport_gen = self.airport_gen + 1
    self.screen_id = id
    if id == "radar" then
        self:_ensure_background()
    end
    UIManager:setDirty(self, "full")
end

function Frame:_header(bb, L, title)
    local y = math.floor(10 * L.scale)
    draw_fit(bb, title, L.margin, y, L.w - 2 * L.margin,
        math.floor(24 * L.scale), true, BLACK)
    local line_y = L.header_h - math.floor(10 * L.scale)
    bb:paintRect(L.margin, line_y, L.w - 2 * L.margin, 3, BLACK)
    return L.header_h + math.floor(16 * L.scale)
end

function Frame:_paint_notice(bb, L, y)
    if not self.notice then return y end
    local size = math.floor(17 * L.scale)
    draw_fit(bb, self.notice, L.margin, y, L.w - 2 * L.margin,
        size, false, DARK_GRAY)
    return y + math.floor(40 * L.scale)
end

--------------------------------------------------------------------------
-- レーダー画面
--------------------------------------------------------------------------

function Frame:_fetch_status_text()
    local state = self.fetch_state
    if state == "fetching" then
        return "取得中…"
    elseif state == "offline" then
        return "オフライン（Wi-Fi未接続）"
    elseif state == "battery_stop" then
        return "電池残量低下のため取得停止中"
    elseif state == "failed" then
        return "取得失敗: " .. tostring(self.fetch_error)
    elseif self.fetched_at then
        local age = os.time() - self.fetched_at
        return string.format("取得 %s（%d秒前）",
            os.date("%H:%M:%S", self.fetched_at), age)
    end
    return "未取得"
end

-- 電池アイコン（外枠＋残量比例の塗り＋端子）。幅を返す。
local function draw_battery_icon(bb, x, y, scale, percent, charging)
    local w = math.floor(44 * scale)
    local h = math.floor(22 * scale)
    local t = math.max(2, math.floor(3 * scale))
    bb:paintRect(x, y, w, t, BLACK)
    bb:paintRect(x, y + h - t, w, t, BLACK)
    bb:paintRect(x, y, t, h, BLACK)
    bb:paintRect(x + w - t, y, t, h, BLACK)
    bb:paintRect(x + w + 2, y + math.floor(h / 4),
        math.floor(5 * scale), math.floor(h / 2), BLACK)
    local inner_w = w - 2 * t - 4
    local fill = math.floor(inner_w * math.max(0,
        math.min(100, percent)) / 100)
    if fill > 0 then
        bb:paintRect(x + t + 2, y + t + 2, fill, h - 2 * t - 4,
            charging and BLACK or DARK_GRAY)
    end
    return w + math.floor(7 * scale)
end

function Frame:_paint_radar(bb, L)
    local profile = self:_current_profile()
    local scale = L.scale
    -- ヘッダー：プロファイル名（タップでセレクタ）、座標、状態。
    -- 実機ではフォントサイズがDPI換算で約1.7倍に描かれるため、
    -- サイズは控えめにし、文字と区切り線を離す（2026-12-19実機確認）。
    -- 座標・レンジ・機体数は表示しない（2026-12-19実機確認）。
    -- 右上：取得情報＋電池アイコン＋パーセントを横並びにする。
    -- プロファイル名はこの右上ブロックと重ならない幅へ収める。
    local status = self:_fetch_status_text()
    local status_size = math.floor(17 * scale)
    local status_dimen = text_dimen(status, status_size, false)
    local capacity, charging = battery_info()
    local batt_text = capacity and string.format("%d%%%s", capacity,
        charging and " 充電" or "") or ""
    local batt_dimen = text_dimen(batt_text, status_size, false)
    local icon_w = capacity and math.floor(51 * scale) or 0
    local gap = math.floor(14 * scale)
    local total_w = status_dimen.w
        + (capacity and (gap + icon_w + math.floor(6 * scale)
            + batt_dimen.w) or 0)
    local hx = L.w - L.margin - total_w
    local hy = math.floor(12 * scale)
    local name_size = math.floor(24 * scale)
    local name_text = fit_text(profile.name, name_size, true,
        hx - L.margin - math.floor(24 * scale))
    local name_dimen = draw_text(bb, name_text, L.margin,
        math.floor(8 * scale), name_size, true, BLACK)
    self:_add_button({
        x = L.margin, y = 0,
        w = name_dimen.w + math.floor(24 * scale),
        h = L.header_h,
    }, function()
        self.screen_id = "selector"
        UIManager:setDirty(self, "full")
    end)
    draw_text(bb, status, hx, hy, status_size, false,
        self.fetch_state == "failed" and BLACK or DARK_GRAY)
    if capacity then
        local ix = hx + status_dimen.w + gap
        draw_battery_icon(bb, ix, hy + math.floor(10 * scale),
            scale, capacity, charging)
        draw_text(bb, batt_text,
            ix + icon_w + math.floor(6 * scale), hy,
            status_size, false, DARK_GRAY)
    end
    bb:paintRect(L.margin, L.header_h - math.floor(10 * scale),
        L.w - 2 * L.margin, 3, BLACK)

    -- レーダー円盤。
    local cx, cy, r = L.radar_cx, L.radar_cy, L.radar_r
    if self.bg_state == "ready" and self.bg then
        self:_paint_background(bb, L)
    end
    -- 4分の1刻みの距離リングと、30度ごとの方位目盛り。
    -- リングは3段ラベルの可読性を妨げない細線とし（内側1px、
    -- 外周2px）、レンジ数値は北東45度の同一方位軸上に揃える。
    -- 地図レイヤーの階調は変更しない。
    for i = 1, 4 do
        local rr = math.floor(r * i / 4)
        draw_circle(bb, cx, cy, rr,
            i == 4 and 2 or 1, i == 4 and BLACK or GRAY)
        local label = tostring(math.floor(self.range_km * i / 4))
        local label_size = math.floor(17 * scale)
        local lx, ly = Adsb.ring_label_point(cx, cy, rr)
        local ld = text_dimen(label, label_size, false)
        -- 数値はリング上ではなく、北東軸に沿ってわずかに
        -- 内側へ寄せ、外周リングに接しないようにする。
        draw_text_halo(bb, label,
            lx - math.floor(ld.w / 2) - math.floor(14 * scale),
            ly - math.floor(ld.h / 2) + math.floor(14 * scale),
            label_size, false, DARK_GRAY, false)
    end
    for deg = 0, 330, 30 do
        local a = math.rad(deg)
        local inner = deg % 90 == 0 and r - math.floor(28 * scale)
            or r - math.floor(16 * scale)
        draw_line(bb,
            math.floor(cx + inner * math.sin(a)),
            math.floor(cy - inner * math.cos(a)),
            math.floor(cx + r * math.sin(a)),
            math.floor(cy - r * math.cos(a)),
            deg % 90 == 0 and 2 or 1, DARK_GRAY)
    end
    -- 北表示はリング内側ではなく、外周上端の外側余白に置く。
    local north_size = math.floor(26 * scale)
    local north_dimen = text_dimen("N", north_size, true)
    draw_text_centered(bb, "N", cx,
        cy - r - north_dimen.h - math.floor(8 * scale),
        north_size, true, BLACK)
    -- 中心マーク。
    bb:paintRect(cx - 3, cy - 3, 7, 7, BLACK)

    if self.bg_state == "missing" then
        draw_text_centered(bb,
            "地図未取得。設定から更新できます",
            cx, cy + math.floor(30 * scale),
            math.floor(26 * scale), false, DARK_GRAY)
    elseif self.bg_state == "generating" then
        draw_text_centered(bb, "背景地図を生成中…",
            cx, cy + math.floor(30 * scale),
            math.floor(26 * scale), false, DARK_GRAY)
    end

    self:_paint_aircraft(bb, L)
    self:_paint_radar_panel(bb, L)
    if self.notice then
        draw_fit(bb, self.notice, L.margin,
            L.content_h - math.floor(40 * scale),
            L.w - L.panel_w - 2 * L.margin,
            math.floor(22 * scale), false, DARK_GRAY)
    end
end

function Frame:_paint_background(bb, L)
    local size = self.bg.size
    local ox = L.radar_cx - math.floor(size / 2)
    local oy = L.radar_cy - math.floor(size / 2)
    -- 高速経路：APIが存在する場合はセッション内のオフスクリーンバッファを貼る
    -- （pcallで確認する。FFIメンバーへのアクセスは、paintLineで判明したように、
    -- 存在しない場合に例外になる）。
    if not self.bg.bb then
        local ok, off = pcall(Blitbuffer.new, size, size,
            Blitbuffer.TYPE_BB8)
        if ok and off then
            off:paintRect(0, 0, size, size, WHITE)
            for _, s in ipairs(self.bg.spans) do
                off:paintRect(s.x, s.y, s.w, 1, gray4_color(s.g))
            end
            self.bg.bb = off
        end
    end
    if self.bg.bb then
        local ok, blit = pcall(function()
            return bb.blitFrom
        end)
        if ok and type(blit) == "function" then
            local ok2 = pcall(blit, bb, self.bg.bb, ox, oy,
                0, 0, size, size)
            if ok2 then return end
        end
    end
    for _, s in ipairs(self.bg.spans) do
        bb:paintRect(ox + s.x, oy + s.y, s.w, 1, gray4_color(s.g))
    end
end

function Frame:_paint_aircraft(bb, L)
    local cx, cy, r = L.radar_cx, L.radar_cy, L.radar_r
    local items = {}
    for _, ac in ipairs(self.aircraft) do
        local x = cx + ac.x_km / self.range_km * r
        local y = cy - ac.y_km / self.range_km * r
        items[#items + 1] = {
            ac = ac, x = math.floor(x), y = math.floor(y),
        }
    end
    self.radar_items = items
    local label_size = math.floor(15 * L.scale)
    -- 行間は文字サイズの約1.25倍とる。1.05倍では3行が
    -- 被った（2026-12-19実機確認）。
    local line_h = math.floor(label_size * 1.25)
    -- 3段ラベルは内容を省略せず、衝突するラベルだけ近傍の
    -- 空き位置へオフセットして引き出し線で結ぶ（仕様書6.1）。
    -- 配置範囲は右ペインとヘッダー・タブを避ける。
    local chosen, rects = Adsb.place_labels(items,
        DeviceLogic.label_cap(
            self.settings:get("max_labels") or 20, L.light),
        self.selected_hex, self.settings:get("units"),
        function(lines)
            local w = 0
            for _, line in ipairs(lines) do
                local d = text_dimen(line, label_size, false)
                if d.w > w then w = d.w end
            end
            return w, line_h * #lines
        end,
        {
            x = math.floor(8 * L.scale),
            y = L.header_h + math.floor(4 * L.scale),
            w = L.w - L.panel_w - math.floor(16 * L.scale),
            h = L.content_h - L.header_h
                - math.floor(8 * L.scale),
        }, {
            -- 軽量モードでは衝突回避の候補探索を減らす。
            -- 候補オフセットは画面比で縮める（PW3では不変）。
            max_steps = DeviceLogic.label_candidate_steps(
                L.light),
            offset_scale = L.scale,
        })
    self.label_rects = rects
    -- 空港オーバーレイは航空機記号・ラベルの下に描く。
    -- 空港ラベルは航空機ラベルと重なる場合に落とすため、
    -- 選択済みラベル矩形を渡す。
    self:_paint_airports(bb, L, rects)
    -- 引き出し線は記号・ラベルの下に細線で描く。ダークモード
    -- ではパレット入替により薄い灰になる。
    for i, item in ipairs(items) do
        if chosen[i] and rects[i].leader then
            draw_line(bb, item.x, item.y,
                rects[i].anchor_x, rects[i].anchor_y,
                1, DARK_GRAY)
        end
    end
    for _, item in ipairs(items) do
        self:_paint_aircraft_symbol(bb, L, item)
    end
    for i, item in ipairs(items) do
        if chosen[i] then
            local rect = rects[i]
            -- 白地は敷かない。白い縁取りだけを付け、背景地図が
            -- 文字の隙間から見えるようにする（2026-12-19実機確認）。
            -- ダークモードでは縁取りが黒になる。選択中は縁取りを
            -- 太くして強調する。
            local selected = item.ac.hex == self.selected_hex
            for j, line in ipairs(rect.lines) do
                draw_text_halo(bb, line,
                    rect.x + math.floor(4 * L.scale + 0.5),
                    rect.y + math.floor(2 * L.scale + 0.5)
                        + (j - 1) * line_h,
                    label_size, false,
                    item.ac.freshness == "stale" and GRAY or BLACK,
                    selected)
            end
        end
    end
end

-- 空港・滑走路オーバーレイ（仕様書4.6）。表示方式はレンジで
-- 決まる：50km以上は点＋コード、30kmは点＋名称、10kmは
-- 滑走路両端を結ぶ線（幅は実寸に比例させない）＋名称。
-- ラベルは航空機ラベルと同じ白い縁取りで、不透明な地は敷かない。
function Frame:_paint_airports(bb, L, aircraft_rects)
    if not self.settings:get("show_airports") then return end
    if self.airports_state ~= "ready" or not self.airports then
        return
    end
    local profile = self:_current_profile()
    local cx, cy, r = L.radar_cx, L.radar_cy, L.radar_r
    local mode = Airports.display_mode(self.range_km)
    local items = Airports.visible(self.airports, self.range_km,
        function(lat, lon)
            local dist = Projection.distance_bearing(
                profile.lat, profile.lon, lat, lon)
            return dist
        end,
        -- 軽量モードではラベル上限だけを下げ、空港点と
        -- 滑走路線は従来どおり描く。
        L.light and DeviceLogic.airport_label_cap(mode,
            Airports.MAX_LABELS[mode], true) or nil)
    local label_size = math.floor(13 * L.scale)
    local drawn_rects = {}
    for _, rect in pairs(aircraft_rects or {}) do
        drawn_rects[#drawn_rects + 1] = rect
    end
    local function to_screen_km(x_km, y_km)
        return math.floor(cx + x_km / self.range_km * r + 0.5),
            math.floor(cy - y_km / self.range_km * r + 0.5)
    end
    for _, item in ipairs(items) do
        local airport = item.airport
        local x_km, y_km = Projection.forward(
            profile.lat, profile.lon, airport.lat, airport.lon)
        local x, y = to_screen_km(x_km, y_km)
        -- 滑走路線（10kmレンジのみ）。円盤でクリップする。
        if item.runways then
            for _, runway in ipairs(item.runways) do
                local lx, ly = Projection.forward(
                    profile.lat, profile.lon,
                    runway.le_lat, runway.le_lon)
                local hx, hy = Projection.forward(
                    profile.lat, profile.lon,
                    runway.he_lat, runway.he_lon)
                local cx1, cy1, cx2, cy2 =
                    Airports.clip_segment_circle(
                        lx, ly, hx, hy, self.range_km)
                if cx1 then
                    local sx1, sy1 = to_screen_km(cx1, cy1)
                    local sx2, sy2 = to_screen_km(cx2, cy2)
                    draw_line(bb, sx1, sy1, sx2, sy2,
                        math.max(3, math.floor(4 * L.scale)),
                        DARK_GRAY)
                end
            end
        end
        -- 空港点：小さな円と中心点。
        local pr = math.max(4, math.floor(7 * L.scale))
        draw_circle(bb, x, y, pr, 2, DARK_GRAY)
        bb:paintRect(x - 2, y - 2, 5, 5, DARK_GRAY)
        -- ラベル：上限内かつ既存ラベルと重ならない場合のみ。
        if item.label_allowed then
            local dimen = text_dimen(item.label, label_size, false)
            local rect = {
                x = x + pr + math.floor(6 * L.scale),
                y = y - math.floor(dimen.h / 2),
                w = dimen.w + 4, h = dimen.h + 4,
            }
            local collides = false
            for _, other in ipairs(drawn_rects) do
                if rect.x < other.x + other.w
                        and other.x < rect.x + rect.w
                        and rect.y < other.y + other.h
                        and other.y < rect.y + rect.h then
                    collides = true
                    break
                end
            end
            if not collides then
                draw_text_halo(bb, item.label, rect.x, rect.y,
                    label_size, false, DARK_GRAY, false)
                drawn_rects[#drawn_rects + 1] = rect
            end
        end
    end
end

function Frame:_paint_aircraft_symbol(bb, L, item)
    local ac = item.ac
    local x, y = item.x, item.y
    local size = math.floor(16 * L.scale)
    local color = ac.freshness == "stale" and GRAY or BLACK
    local selected = ac.hex == self.selected_hex
    if ac.ground then
        -- 地上機：中抜き四角。選択時は二重枠で強調する。
        if selected then
            local outer = size + math.floor(8 * L.scale)
            bb:paintRect(x - outer, y - outer, outer * 2, 3, BLACK)
            bb:paintRect(x - outer, y + outer - 3,
                outer * 2, 3, BLACK)
            bb:paintRect(x - outer, y - outer, 3, outer * 2, BLACK)
            bb:paintRect(x + outer - 3, y - outer,
                3, outer * 2, BLACK)
        end
        local brush = selected and 4 or 3
        bb:paintRect(x - size, y - size, size * 2, brush, color)
        bb:paintRect(x - size, y + size - brush,
            size * 2, brush, color)
        bb:paintRect(x - size, y - size, brush, size * 2, color)
        bb:paintRect(x + size - brush, y - size,
            brush, size * 2, color)
        return
    end
    -- 針路方向を指す三角形（0=北）。
    local heading = math.rad(ac.track_deg or 0)
    local function pt(angle, dist)
        return math.floor(x + dist * math.sin(angle) + 0.5),
            math.floor(y - dist * math.cos(angle) + 0.5)
    end
    local x1, y1 = pt(heading, size * 1.4)
    local x2, y2 = pt(heading + math.rad(140), size)
    local x3, y3 = pt(heading - math.rad(140), size)
    local brush = selected and 5 or 3
    draw_line(bb, x1, y1, x2, y2, brush, color)
    draw_line(bb, x2, y2, x3, y3, brush, color)
    draw_line(bb, x3, y3, x1, y1, brush, color)
    if selected then
        -- 選択中は二重の円で他機と明確に区別する。
        draw_circle(bb, x, y, size * 2, 3, BLACK)
        draw_circle(bb, x, y,
            size * 2 + math.floor(8 * L.scale), 2, BLACK)
    end
end

function Frame:_paint_radar_panel(bb, L)
    local scale = L.scale
    -- 円盤と右ペインの境界は1pxの区切り線で示す。
    bb:paintRect(L.w - L.panel_w, L.header_h, 1,
        L.content_h - L.header_h, GRAY)
    local x = L.w - L.panel_w + math.floor(16 * scale)
    local w = L.panel_w - math.floor(32 * scale)
    local y = L.header_h + math.floor(20 * scale)
    draw_text(bb, "レンジ", x, y - math.floor(14 * scale),
        math.floor(18 * scale), true, DARK_GRAY)
    y = y + math.floor(36 * scale)
    local btn_w = math.floor((w - math.floor(16 * scale)) / 2)
    local btn_h = math.floor(64 * scale)
    for i, range_km in ipairs(RANGES) do
        local col = (i - 1) % 2
        local row = math.floor((i - 1) / 2)
        local rect = {
            x = x + col * (btn_w + math.floor(16 * scale)),
            y = y + row * (btn_h + math.floor(14 * scale)),
            w = btn_w, h = btn_h,
        }
        self:_draw_button(bb, L, rect, range_km .. " km",
            range_km == self.range_km,
            function() self:_set_range(range_km) end)
    end
    y = y + 3 * (btn_h + math.floor(14 * scale))
        + math.floor(10 * scale)
    local fetch_rect = { x = x, y = y, w = w, h = btn_h }
    self:_draw_button(bb, L, fetch_rect, "更新", false,
        function() self:_fetch_now() end)
    y = y + btn_h + math.floor(28 * scale)
    -- 選択中航空機の概要。1回目のタップで選択、同じ機体への
    -- 2回目のタップで便詳細画面へ遷移する。コールサインと
    -- 機種を見出し化し、以下はラベル付き行と1px区切り線で
    -- コンパクトに整理する。
    draw_text(bb, "選択中", x, y, math.floor(18 * scale),
        true, DARK_GRAY)
    y = y + math.floor(34 * scale)
    local selected = nil
    for _, ac in ipairs(self.aircraft) do
        if ac.hex == self.selected_hex then
            selected = ac
            break
        end
    end
    local line_size = math.floor(17 * scale)
    if selected then
        local profile = self:_current_profile()
        local _, bearing = Projection.distance_bearing(
            profile.lat, profile.lon, selected.lat, selected.lon)
        local lines = Adsb.label_lines(selected,
            self.settings:get("units"))
        local head = lines[1]
        if selected.type_code then
            head = head .. "  " .. selected.type_code
        end
        draw_cell(bb, head, x, y, w,
            math.floor(22 * scale), true, BLACK)
        y = y + math.floor(38 * scale)
        bb:paintRect(x, y, w, 1, GRAY)
        y = y + math.floor(10 * scale)
        local rate = selected.baro_rate_fpm
            and string.format("%d ft/min",
                math.floor(selected.baro_rate_fpm)) or "不明"
        local rows = {
            { "距離・方位", string.format("%.1f km / %d°",
                selected.dist_km or 0,
                math.floor(bearing + 0.5)) },
            { "高度・昇降率",
                (lines[2] or "不明") .. " / " .. rate },
            { "速度・針路", (lines[3] or "不明") .. " / "
                .. (selected.track_deg and string.format("%d°",
                    math.floor(selected.track_deg + 0.5))
                    or "不明") },
            { "ICAO", selected.hex },
        }
        -- ラベル列と値列のX座標を分離する。ラベル列幅は
        -- ラベルの実寸から求め（固定幅では実機の文字が
        -- 値へ重なった）、値列はその右から始める。
        local label_w = 0
        for _, row in ipairs(rows) do
            local lw = text_dimen(row[1], line_size, false).w
            if lw > label_w then label_w = lw end
        end
        label_w = label_w + math.floor(18 * scale)
        local max_label_w = w - math.floor(150 * scale)
        if label_w > max_label_w then label_w = max_label_w end
        for _, row in ipairs(rows) do
            draw_cell(bb, row[1], x, y,
                label_w - math.floor(12 * scale),
                line_size, false, LABEL_GRAY)
            draw_cell(bb, row[2], x + label_w, y,
                w - label_w, line_size, false, BLACK)
            y = y + math.floor(32 * scale)
            bb:paintRect(x, y - math.floor(6 * scale), w, 1, GRAY)
        end
        y = y + math.floor(6 * scale)
        draw_text(bb, "もう一度タップで便詳細", x, y, line_size,
            false, DARK_GRAY)
        y = y + math.floor(30 * scale)
    else
        draw_text(bb, "機体をタップで選択", x, y, line_size,
            false, DARK_GRAY)
        y = y + math.floor(30 * scale)
    end
    -- 出典表示、常時表示（仕様書4.1／5.1）。下部タブの
    -- 「閉じる」の真上に右寄せで置く（2026-12-19実機確認）。
    -- 白地は敷かず、白い縁取りのみで描く。
    local attr_size = math.floor(13 * scale)
    -- クレジットは下部タブとの間に十分な余白を確保する
    -- （2行目の下端からタブ上端まで24px相当以上空ける）。
    local attr_y = L.content_h - math.floor(88 * scale)
    local credit1 = "地図: 国土地理院 最適化ベクトルタイル（加工）"
    local credit2 = "航空機: adsb.fi Open Data"
    draw_text_halo(bb, credit1,
        L.w - L.margin - text_dimen(credit1, attr_size, false).w,
        attr_y, attr_size, false, DARK_GRAY, false)
    draw_text_halo(bb, credit2,
        L.w - L.margin - text_dimen(credit2, attr_size, false).w,
        attr_y + math.floor(26 * scale), attr_size, false,
        DARK_GRAY, false)
end

function Frame:_set_range(range_km)
    if range_km == self.range_km then return end
    self.range_km = range_km
    self.generation = self.generation + 1
    if self.settings:get("write_back_range") then
        local profile = self:_current_profile()
        if profile.kind == "builtin" then
            self.profile_state.range_overrides[profile.id] = range_km
        else
            for _, p in ipairs(self.profile_state.user_profiles) do
                if p.id == profile.id then
                    p.default_range_km = range_km
                end
            end
        end
        self:_save_profiles()
    end
    self:_ensure_background()
    UIManager:setDirty(self, "full")
    self:_schedule(0.3, function() self:_fetch_now() end)
end

--------------------------------------------------------------------------
-- 便詳細画面（Phase 2、仕様書6.2）
--------------------------------------------------------------------------

-- 便詳細を開く。推定経路の照会はこのときだけ行う。
function Frame:_open_flight()
    self.screen_id = "flight"
    -- 位置は開くたびに小数第3位の既定へ戻す。
    self.detail_pos_full = false
    UIManager:setDirty(self, "full")
    local ac = self.detail_ac
    if ac and Route.usable_callsign(ac.callsign) then
        self:_fetch_route(ac.callsign, false)
    else
        self:_cancel_route_query(false)
        self.route_state = { status = "none" }
    end
end

-- 実行中の照会を中止する。ソケットを閉じ、世代番号を進めて
-- 遅れて届く結果を表示にもキャッシュにも入れない。
-- show_message時は「照会を中止した」状態にする。画面を離れる
-- 場合は表示先が無いため、黙って捨てる。
function Frame:_cancel_route_query(show_message)
    self.route_gen = self.route_gen + 1
    -- 近傍推定の行経路照会キューも同じ世代で管理するため、
    -- 照会の中止はキューと表示ページ署名の破棄を伴う。
    -- 空港一覧へ戻れば描画時に未照会分だけ再びキューへ入る。
    self.nearby_route_queue = nil
    self.nearby_route_sig = nil
    local job = self.route_job
    if job then
        job.cancelled = true
        if job.task then
            UIManager:unschedule(job.task)
            self.timers[job.task] = nil
            job.task = nil
        end
        if job.conn then
            job.conn:close()
        end
        self.route_job = nil
    end
    if self.route_state
            and self.route_state.status == "fetching" then
        self.route_state = {
            callsign = self.route_state.callsign,
            status = "cancelled",
        }
        if show_message then
            UIManager:setDirty(self, "ui")
        end
    end
end

-- 照会結果の確定。世代が進んでいたら（中止・離脱・別機体）
-- 表示もキャッシュも更新しない。opts.on_finishがあれば
-- （近傍推定の行照会）確定後に呼ぶ。statusは "done"（照会
-- できた。経路不明のnilも含む）か "unavailable"（非ブロッ
-- キング照会が使えず照会自体をしていない）であり、後者は
-- キャッシュへ入れない（便詳細での照会を妨げないため）。
function Frame:_finish_route(cs, gen, route, opts)
    if gen ~= self.route_gen or self.closed then return end
    local status = (opts and opts.status) or "done"
    if status == "done" then
        self.route_cache[cs] = { at = os.time(), route = route }
    end
    if self.route_state
            and self.route_state.callsign == cs
            and self.route_state.status == "fetching" then
        self.route_state = {
            callsign = cs, status = "done", route = route,
        }
        if self.screen_id == "flight" then
            UIManager:setDirty(self, "ui")
        end
    end
    if opts and opts.on_finish then
        opts.on_finish(route, status)
    end
end

-- 非ブロッキング照会が使える見込みかどうか。近傍推定の行
-- 照会はこれが使える場合だけ行い、同期リクエストで画面を
-- 止めることはしない（仕様書6.4）。
function Frame:_route_async_available()
    if self.route_async_broken then return false end
    if self.route_transport_factory then return true end
    local ok_sock, socket = pcall(require, "socket")
    local ok_ssl, ssl = pcall(require, "ssl")
    return ok_sock and socket and socket.tcp
        and ok_ssl and ssl and ssl.wrap and true or false
end

-- キャッシュが新鮮ならそのエントリを返す。経路不明（routeが
-- nil）の失敗結果も10分間は保持し、繰り返し照会しない。
function Frame:_route_cached(cs)
    local cached = cs and self.route_cache[cs] or nil
    if cached and os.time() - cached.at < 600 then
        return cached
    end
    return nil
end

local function decode_route_body(body)
    if not body then return nil end
    local ok_json, json = pcall(require, "json")
    if ok_json and json and json.decode then
        local ok, decoded = pcall(json.decode, body)
        if ok then
            return Route.parse(decoded)
        end
    end
    return nil
end

-- 非ブロッキング照会が使えない場合の同期フォールバック。
-- リクエスト中はタップを処理できないため、この経路では
-- 中止ボタンも戻る操作も効かない。開始前の世代確認と
-- 完了後の世代確認で、結果の取り違えだけは防ぐ。
function Frame:_fetch_route_sync(cs, gen, url, opts)
    self:_schedule(0.5, function()
        if gen ~= self.route_gen then return end
        local route = nil
        local body, code = https_get(url, nil, 10)
        if body and code == 200 then
            route = decode_route_body(body)
        end
        self:_finish_route(cs, gen, route, opts)
    end)
end

-- 非ブロッキング照会が使えない場合の確定。便詳細（allow_sync）
-- では同期リクエストへ落とし、近傍推定の行照会では照会自体を
-- 諦めて "unavailable" とする。以後の行照会も止めるため、
-- 使えないことはセッション内へ記録する。
function Frame:_route_async_unavailable(cs, gen, url, opts)
    self.route_async_broken = true
    if opts and opts.allow_sync == false then
        local finish_opts = {
            status = "unavailable",
            on_finish = opts.on_finish,
        }
        self:_finish_route(cs, gen, nil, finish_opts)
    else
        self:_fetch_route_sync(cs, gen, url, opts)
    end
end

-- 非ブロッキング照会ジョブの開始。URLはhttpsのみ扱う。
-- opts.allow_sync=false（近傍推定の行照会）では、非ブロッ
-- キングが使えない場合に同期へ落とさず諦める。
function Frame:_start_route_job(cs, gen, url, redirects, opts)
    local host, port, path = url:match(
        "^https://([^/:]+):?(%d*)(/?.*)$")
    if not host then
        self:_route_async_unavailable(cs, gen, url, opts)
        return
    end
    port = tonumber(port) or 443
    if path == "" then path = "/" end
    local factory = self.route_transport_factory
        or route_transport_factory
    local conn = factory(host, port)
    if not conn then
        self:_route_async_unavailable(cs, gen, url, opts)
        return
    end
    local request = table.concat({
        "GET " .. path .. " HTTP/1.1",
        "Host: " .. host,
        "User-Agent: adsbradar/" .. VERSION
            .. " (Kindle; personal, non-commercial)",
        "Accept: application/json",
        "Connection: close",
        "",
        "",
    }, "\r\n")
    local job = {
        cs = cs, gen = gen, conn = conn, url = url, opts = opts,
        stage = "connect", request = request, raw = {},
        deadline = os.time() + 8, polls = 0,
        redirects = redirects or 0, cancelled = false,
        task = nil,
    }
    self.route_job = job
    self:_route_job_poll(job)
end

function Frame:_route_job_poll(job)
    job.task = self:_schedule(0.1, function()
        job.task = nil
        self:_route_job_step(job)
    end)
end

-- ジョブを1段進める。各段の合間に中止・期限を確認する。
function Frame:_route_job_step(job)
    if job.cancelled or job.gen ~= self.route_gen
            or self.closed then
        job.conn:close()
        if self.route_job == job then
            self.route_job = nil
        end
        return
    end
    job.polls = job.polls + 1
    if os.time() > job.deadline or job.polls > 200 then
        -- 期限切れは経路情報なしとして確定する。同期への
        -- フォールバックはしない（さらに待たせるため）。
        job.conn:close()
        if self.route_job == job then
            self.route_job = nil
        end
        self:_finish_route(job.cs, job.gen, nil, job.opts)
        return
    end
    local result, data
    if job.stage == "connect" then
        result, data = job.conn:connect_step()
        if result == "done" then job.stage = "handshake" end
    elseif job.stage == "handshake" then
        result, data = job.conn:handshake_step()
        if result == "done" then job.stage = "send" end
    elseif job.stage == "send" then
        result, data = job.conn:send_step(job.request)
        if result == "done" then job.stage = "receive" end
    else
        result, data = job.conn:receive_step()
        if result == "data" then
            job.raw[#job.raw + 1] = data
            local _, _, _, complete = Route.parse_http(
                table.concat(job.raw))
            if complete then
                self:_route_job_complete(job)
                return
            end
            self:_route_job_poll(job)
            return
        elseif result == "closed" then
            self:_route_job_complete(job)
            return
        end
    end
    if result == "done" or result == "wait" then
        self:_route_job_poll(job)
    else
        -- 段の失敗：便詳細では同期リクエストで一度だけ試し
        -- 直し、行照会では諦めて以後の行照会も止める。
        logger.warn("adsbradar: route query async failed:",
            job.stage, data)
        job.conn:close()
        if self.route_job == job then
            self.route_job = nil
        end
        self:_route_async_unavailable(
            job.cs, job.gen, job.url, job.opts)
    end
end

-- 応答が揃った（または接続が閉じた）ときの確定処理。
function Frame:_route_job_complete(job)
    job.conn:close()
    if self.route_job == job then
        self.route_job = nil
    end
    local code, body, headers = Route.parse_http(
        table.concat(job.raw))
    local location = headers and headers.location
    if code and code >= 300 and code < 400 and location
            and job.redirects < 3 then
        self:_start_route_job(job.cs, job.gen, location,
            job.redirects + 1, job.opts)
        return
    end
    local route = nil
    if code == 200 then
        route = decode_route_body(body)
    end
    self:_finish_route(job.cs, job.gen, route, job.opts)
end

-- adsbdbへの照会。セッション内キャッシュ（10分）を使い、
-- 繰り返し照会しない。結果はディスクへ保存しない。
function Frame:_fetch_route(callsign, force)
    -- 前の照会が残っていれば中止してから始める。
    self:_cancel_route_query(false)
    local cs = Route.usable_callsign(callsign)
    if not cs then
        self.route_state = { status = "none" }
        return
    end
    local cached = self:_route_cached(cs)
    if not force and cached then
        self.route_state = {
            callsign = cs, status = "done", route = cached.route,
        }
        UIManager:setDirty(self, "ui")
        return
    end
    if not network_connected() then
        self.route_state = { callsign = cs, status = "offline" }
        UIManager:setDirty(self, "ui")
        return
    end
    self.route_state = { callsign = cs, status = "fetching" }
    UIManager:setDirty(self, "ui")
    -- 照会中状態と中止ボタンを描画させてから開始する。
    local gen = self.route_gen
    self:_schedule(0.3, function()
        if gen ~= self.route_gen then return end
        self:_start_route_job(cs, gen, Route.build_url(cs), 0)
    end)
end

function Frame:_paint_flight(bb, L)
    local scale = L.scale
    local ac = self.detail_ac
    if not ac then
        local y = self:_header(bb, L, "便詳細")
        draw_text(bb,
            "機体が選択されていない。レーダーで機体をタップすること。",
            L.margin, y + math.floor(24 * scale),
            math.floor(20 * scale), false, DARK_GRAY)
        return
    end
    -- 現在の取得結果に居るかどうかで信号消失を判定する。
    local present = false
    for _, other in ipairs(self.aircraft) do
        if other.hex == ac.hex then
            present = true
            ac = other
            break
        end
    end
    local name = Adsb.clean_callsign(ac.callsign)
        or ac.registration or ac.hex
    local title = "便詳細：" .. name
    if not present then
        title = title .. "（信号消失）"
    end
    local y = self:_header(bb, L, title)
    y = self:_paint_notice(bb, L, y)
    local profile = self:_current_profile()
    local dist, bearing = Projection.distance_bearing(
        profile.lat, profile.lon, ac.lat, ac.lon)
    local units = self.settings:get("units")
    local function alt_text()
        if ac.ground then return "地上" end
        if not ac.alt_ft then return "不明" end
        if units == "metric" then
            return string.format("%d m",
                math.floor(ac.alt_ft * 0.3048 + 0.5))
        end
        return string.format("%d ft（FL%d）",
            math.floor(ac.alt_ft + 0.5),
            math.floor(ac.alt_ft / 100 + 0.5))
    end
    local function speed_text()
        if not ac.gs_kt then return "不明" end
        if units == "metric" then
            return string.format("%d km/h",
                math.floor(ac.gs_kt * 1.852 + 0.5))
        end
        return string.format("%d kt",
            math.floor(ac.gs_kt + 0.5))
    end
    local age = self.detail_seen_at
        and (os.time() - self.detail_seen_at) or nil
    -- 鮮度は簡素に示す（2026-12-19実機確認）。
    local freshness
    if present then
        local seen = ac.seen_pos_s
            and math.floor(ac.seen_pos_s) or age or 0
        freshness = string.format("受信中（%d秒前）", seen)
    else
        freshness = string.format("信号消失：%s秒前",
            age and tostring(age) or "不明")
    end
    -- 第3要素が真の行は値を太字で強調する。
    local rows = {
        { "コールサイン", Adsb.clean_callsign(ac.callsign)
                or "不明", true },
        { "ICAOアドレス", ac.hex },
        { "登録番号", ac.registration or "不明" },
        { "機種", ac.type_code or "不明" },
        { "高度", alt_text(), true },
        { "地上速度", speed_text() },
        { "針路", ac.track_deg and string.format("%d°",
            math.floor(ac.track_deg + 0.5)) or "不明" },
        { "昇降率", ac.baro_rate_fpm and string.format(
            "%+d ft/min", math.floor(ac.baro_rate_fpm))
            or "不明", true },
        { "スコーク", ac.squawk or "不明" },
        { "中心からの距離", string.format("%.1f km", dist) },
        { "中心からの方位", string.format("%d°",
            math.floor(bearing + 0.5)) },
        { "位置", Adsb.position_text(ac.lat, ac.lon,
            self.detail_pos_full) },
        { "データ鮮度", freshness, true },
    }
    -- 左列：項目と値を1pxの区切り線で並べる（空港タブの表と
    -- 同じ地・線・文字色。ゼブラストライプは使わない）。
    -- ラベルは濃い灰、値は黒とし、省略記号では切らない。
    local left_w = math.floor(620 * scale)
    local label_w = math.floor(250 * scale)
    local row_h = math.floor(54 * scale)
    local row_size = math.floor(19 * scale)
    local ry = y
    for _, row in ipairs(rows) do
        local text_y = ry + math.floor(8 * scale)
        draw_text(bb, row[1], L.margin, text_y,
            row_size, true, LABEL_GRAY)
        draw_cell(bb, row[2], L.margin + label_w, text_y,
            left_w - label_w, row_size, row[3] or false, BLACK)
        if row[1] == "位置" then
            -- 行タップで小数第3位とフル桁（第6位）を切り替える。
            self:_add_button({
                x = L.margin, y = ry, w = left_w, h = row_h,
            }, function()
                self.detail_pos_full = not self.detail_pos_full
                UIManager:setDirty(self, "ui")
            end)
        end
        bb:paintRect(L.margin, ry + row_h - 1, left_w, 1, GRAY)
        ry = ry + row_h
    end
    -- 右列：高度履歴スパークラインと推定経路。外周の余白と
    -- 列間のガターは左列・画面全体と揃える。
    local rx = L.margin + left_w + math.floor(56 * scale)
    local rw = L.w - rx - L.margin
    local spark_h = math.floor(280 * scale)
    local points = self.history:points(ac.hex)
    local gap_s = self:_interval() * 2
    local spark = History.sparkline(points,
        rw - math.floor(16 * scale),
        spark_h - math.floor(16 * scale), gap_s)
    local function axis_alt(ft)
        if units == "metric" then
            return string.format("%d m",
                math.floor(ft * 0.3048 + 0.5))
        end
        return string.format("%d ft", math.floor(ft + 0.5))
    end
    -- 見出し行：最高・最低・現在は枠の外（見出し行）に置き、
    -- 折れ線と重ねない。現在高度は単位設定に従う。
    local head_size = math.floor(20 * scale)
    local head_dimen = draw_text(bb, "高度履歴", rx, y,
        head_size, true, BLACK)
    local stats = {}
    if #spark.segments > 0 then
        stats[#stats + 1] = "最高 " .. axis_alt(spark.max_alt)
        stats[#stats + 1] = "最低 " .. axis_alt(spark.min_alt)
    end
    if ac.ground then
        stats[#stats + 1] = "現在 地上"
    elseif ac.alt_ft then
        stats[#stats + 1] = "現在 " .. axis_alt(ac.alt_ft)
    end
    if #stats > 0 then
        local stats_x = rx + head_dimen.w
            + math.floor(24 * scale)
        draw_cell(bb, table.concat(stats, " / "), stats_x,
            y + math.floor(4 * scale), rx + rw - stats_x,
            math.floor(16 * scale), false, LABEL_GRAY)
    end
    local spark_y = y + math.floor(44 * scale)
    bb:paintRect(rx, spark_y, rw, 2, BLACK)
    bb:paintRect(rx, spark_y + spark_h - 2, rw, 2, BLACK)
    bb:paintRect(rx, spark_y, 2, spark_h, BLACK)
    bb:paintRect(rx + rw - 2, spark_y, 2, spark_h, BLACK)
    if #spark.segments == 0 then
        draw_text_centered(bb, "履歴なし（受信を続けると蓄積される）",
            rx + math.floor(rw / 2),
            spark_y + math.floor(spark_h / 2 - 14 * scale),
            math.floor(17 * scale), false, DARK_GRAY)
    else
        local ox = rx + math.floor(8 * scale)
        local oy = spark_y + math.floor(8 * scale)
        for _, segment in ipairs(spark.segments) do
            if #segment == 1 then
                bb:paintRect(ox + segment[1].x - 3,
                    oy + segment[1].y - 3, 7, 7, BLACK)
            end
            for i = 2, #segment do
                draw_line(bb,
                    ox + segment[i - 1].x, oy + segment[i - 1].y,
                    ox + segment[i].x, oy + segment[i].y,
                    3, BLACK)
            end
        end
        -- 最新点を四角で示す（現在高度の位置）。
        local last_segment = spark.segments[#spark.segments]
        local last_point = last_segment[#last_segment]
        bb:paintRect(ox + last_point.x - 4,
            oy + last_point.y - 4, 9, 9, BLACK)
        local span_min = math.max(1,
            math.floor((spark.t1 - spark.t0) / 60 + 0.5))
        draw_text(bb, string.format(
            "過去約%d分（欠測区間は線を引かない）", span_min),
            rx, spark_y + spark_h + math.floor(12 * scale),
            math.floor(15 * scale), false, DARK_GRAY)
    end
    -- 推定経路（adsbdb）。推定である旨を明示する。空港は
    -- 空港タブと同じ短い都市名で示し、省略記号では切らない。
    local route_y = spark_y + spark_h + math.floor(64 * scale)
    draw_text(bb, "推定経路（adsbdb）", rx, route_y,
        math.floor(20 * scale), true, BLACK)
    route_y = route_y + math.floor(46 * scale)
    local state = self.route_state
    local route_size = math.floor(18 * scale)
    -- 推定経路ブロックの行間はわずかに広げ、詰まり感をなくす。
    local route_line_h = math.floor(44 * scale)
    local function route_line(text)
        -- 収まらない場合は字を小さくし、それでも収まらなければ
        -- 折り返す。省略記号は使わない。
        if text_dimen(text, min_font_size(), false).w > rw then
            for _, line in ipairs(wrap_text(text, route_size,
                    false, rw, 3)) do
                draw_text(bb, line, rx, route_y, route_size,
                    false, BLACK)
                route_y = route_y + route_line_h
            end
        else
            draw_cell(bb, text, rx, route_y, rw, route_size,
                false, BLACK)
            route_y = route_y + route_line_h
        end
    end
    if not Route.usable_callsign(ac.callsign) then
        route_line("コールサインがないため照会できない。")
    elseif not state or state.status == "fetching" then
        route_line("照会中…")
    elseif state.status == "cancelled" then
        route_line("照会を中止した。")
    elseif state.status == "offline" then
        route_line("オフラインのため照会できない。")
    elseif state.route then
        if state.route.airline then
            route_line(state.route.airline)
        end
        route_line("出発：" .. Route.airport_short_text(
            state.route.origin, AirLabs.short_name))
        route_line("到着：" .. Route.airport_short_text(
            state.route.destination, AirLabs.short_name))
    else
        route_line("経路情報なし。")
    end
    -- 免責注記は小さく、行間を空け、下のアクション行や枠に
    -- 接しない位置に置く。
    route_y = route_y + math.floor(18 * scale)
    local note_size = math.floor(14 * scale)
    draw_cell(bb,
        "コールサインからの推定であり、実際の飛行と",
        rx, route_y, rw, note_size, false, DARK_GRAY)
    route_y = route_y + math.floor(30 * scale)
    draw_cell(bb, "異なる場合がある。",
        rx, route_y, rw, note_size, false, DARK_GRAY)

    -- 下部アクション行：左に経路照会、右にテレメトリ更新。
    -- レーダーへは下部タブで戻るため、戻るボタンは置かない。
    local action_y = L.content_h - math.floor(84 * scale)
    local action_h = math.floor(64 * scale)
    local action_w = math.floor(320 * scale)
    if Route.usable_callsign(ac.callsign) then
        -- 照会中は中止ボタン、それ以外は再照会ボタン。
        if state and state.status == "fetching" then
            self:_draw_button(bb, L, {
                x = L.margin, y = action_y,
                w = action_w, h = action_h,
            }, "照会を中止", false, function()
                self:_cancel_route_query(true)
            end)
        else
            self:_draw_button(bb, L, {
                x = L.margin, y = action_y,
                w = action_w, h = action_h,
            }, "経路を再照会", false, function()
                self:_fetch_route(ac.callsign, true)
            end)
        end
    else
        -- コールサインが無ければ照会できないことを灰色で示す。
        bb:paintRect(L.margin, action_y, action_w, 2, GRAY)
        bb:paintRect(L.margin, action_y + action_h - 2,
            action_w, 2, GRAY)
        bb:paintRect(L.margin, action_y, 2, action_h, GRAY)
        bb:paintRect(L.margin + action_w - 2, action_y,
            2, action_h, GRAY)
        local label = "経路を再照会"
        local label_size = math.floor(19 * scale)
        local dimen = text_dimen(label, label_size, true)
        draw_text(bb, label,
            L.margin + math.floor((action_w - dimen.w) / 2),
            action_y + math.floor((action_h - dimen.h) / 2),
            label_size, true, GRAY)
    end
    self:_draw_button(bb, L, {
        x = L.w - L.margin - action_w, y = action_y,
        w = action_w, h = action_h,
    }, "テレメトリ更新", false, function()
        -- 次回ポーリングを待たず、その場で航空機を取得し直す。
        self:_fetch_now()
    end)
end

--------------------------------------------------------------------------
-- 空港タブ（AirLabs発着表／近傍推定、仕様書6.4）
--
-- APIキーが配置されていればAirLabsの発着表（時刻表・遅延）を
-- 表示し、未設定の場合は案内で止めず、選択空港中心のadsb.fi
-- 近傍推定（到着／出発／地上の切替）へフォールバックする。
-- 近傍推定の行にはadsbdb推定経路の出発・到着IATAコードを
-- 表示し、照会は表示中ページ分だけを1件ずつ順に行う。
-- キーは koreader/settings/adsbradar/airlabs_key.txt から読む
-- だけで、表示・ログ・保存はしない。無料プランは月1,000
-- クエリのため、5分キャッシュと手動更新を基本とする。
--------------------------------------------------------------------------

-- 空港データ未配置時にも選べる主要空港（座標は近傍推定の中心）。
local AIRPORT_PRESETS = {
    { iata = "KIX", name = "関西国際空港",
        lat = 34.427299, lon = 135.244003 },
    { iata = "ITM", name = "大阪国際空港・伊丹",
        lat = 34.780853, lon = 135.440829 },
    { iata = "HND", name = "東京国際空港・羽田",
        lat = 35.549678, lon = 139.786958 },
    { iata = "NRT", name = "成田国際空港",
        lat = 35.768580, lon = 140.388714 },
    { iata = "NGO", name = "中部国際空港",
        lat = 34.858414, lon = 136.805408 },
    { iata = "FUK", name = "福岡空港",
        lat = 33.585899, lon = 130.451004 },
    { iata = "CTS", name = "新千歳空港",
        lat = 42.775200, lon = 141.692283 },
    { iata = "OKA", name = "那覇空港",
        lat = 26.192437, lon = 127.639804 },
}

function Frame:_airlabs_key_path()
    return data_dir() .. "/airlabs_key.txt"
end

-- APIキーを読む。未配置・空・テンプレートのままならnil。
-- 「#」コメント行は読み飛ばす。値は表示にもログにも出さない。
function Frame:_airlabs_key()
    return AirLabs.parse_key(read_file(self:_airlabs_key_path()))
end

-- AirLabs APIを使う設定かどうか。OFFの場合はキーがあっても
-- 近傍推定で表示し、AirLabsへ一切照会しない（クエリ節約）。
function Frame:_airport_api_enabled()
    return self.settings:get("airport_api_enabled") ~= false
end

-- コードシェア便を運航便の1行へ集約するかどうか（既定ON）。
function Frame:_airport_codeshare_aggregate()
    return self.settings:get("airport_codeshare_aggregate")
        ~= false
end

-- 実効時刻が現在時刻の10分前より前の便を非表示にするか
-- どうか（既定OFF。OFFでは一覧の末尾へ回して表示する）。
function Frame:_airport_hide_past()
    return self.settings:get("airport_hide_past") == true
end

function Frame:_airport_iata()
    return AirLabs.normalize_iata(
        self.settings:get("airport_iata")) or "KIX"
end

-- IATAコードから空港情報（名称・座標）を引く。空港データ、
-- 主要プリセットの順に探し、無ければコードだけを返す。
function Frame:_airport_by_iata(iata)
    if self.airports then
        for _, airport in ipairs(self.airports.airports) do
            if airport.iata == iata then
                return airport
            end
        end
    end
    for _, preset in ipairs(AIRPORT_PRESETS) do
        if preset.iata == iata then
            return preset
        end
    end
    return { iata = iata }
end

function Frame:_airport_name(iata)
    local airport = self:_airport_by_iata(iata)
    return airport and airport.name or nil
end

-- 選択肢の一覧。空港データがあればIATAコードを持つ空港を
-- 大きい順・コード順に、無ければ主要プリセットを返す。
-- searchがあればコード・名称・自治体名の部分一致で絞る。
function Frame:_airport_choices(search)
    local choices = {}
    if self.airports then
        local rank = {
            large_airport = 1, medium_airport = 2,
            small_airport = 3,
        }
        for _, airport in ipairs(self.airports.airports) do
            if airport.iata then
                choices[#choices + 1] = airport
            end
        end
        table.sort(choices, function(a, b)
            local ra = rank[a.type] or 9
            local rb = rank[b.type] or 9
            if ra ~= rb then return ra < rb end
            return a.iata < b.iata
        end)
    else
        for _, preset in ipairs(AIRPORT_PRESETS) do
            choices[#choices + 1] = preset
        end
    end
    if search and search ~= "" then
        local needle = search:lower()
        local filtered = {}
        for _, airport in ipairs(choices) do
            local hay = (airport.iata .. " "
                .. (airport.name or "") .. " "
                .. (airport.municipality or "")):lower()
            if hay:find(needle, 1, true) then
                filtered[#filtered + 1] = airport
            end
        end
        choices = filtered
    end
    return choices
end

function Frame:_select_airport(iata)
    local code = AirLabs.normalize_iata(iata)
    if not code then return false end
    self.settings:set("airport_iata", code)
    self.airport_view = "list"
    self.airport_page = 1
    self.airport_direction = "arr"
    self.airport_gen = self.airport_gen + 1
    self:_fetch_airport(false)
    return true
end

function Frame:_airport_iata_dialog()
    local dialog
    dialog = InputDialog:new{
        title = "IATAコード（3文字）",
        input = self:_airport_iata(),
        input_hint = "例: KIX",
        buttons = { {
            { text = "キャンセル",
              callback = function()
                  UIManager:close(dialog)
              end },
            { text = "選択",
              callback = function()
                  local text = dialog:getInputText()
                  UIManager:close(dialog)
                  if not self:_select_airport(text) then
                      UIManager:show(InfoMessage:new{
                          text = "IATAコードは英字3文字で"
                              .. "入力すること（例: KIX）。",
                      })
                  end
              end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Frame:_airport_search_dialog()
    local dialog
    dialog = InputDialog:new{
        title = "空港を検索（コード・名称）",
        input = self.airport_search or "",
        input_hint = "例: KIX、Kansai",
        buttons = { {
            { text = "キャンセル",
              callback = function()
                  UIManager:close(dialog)
              end },
            { text = "検索",
              callback = function()
                  local text = dialog:getInputText()
                  UIManager:close(dialog)
                  text = text and text:match("^%s*(.-)%s*$")
                  self.airport_search =
                      (text and text ~= "") and text or nil
                  self.airport_select_page = 1
                  UIManager:setDirty(self, "full")
              end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Frame:_cancel_airport_auto()
    if self.airport_auto_task then
        UIManager:unschedule(self.airport_auto_task)
        self.timers[self.airport_auto_task] = nil
        self.airport_auto_task = nil
    end
end

-- 自動更新は既定OFF。ONのときだけ、空港タブ表示中に10分ごとに
-- 再取得する（無料枠の消費を抑えるため）。
function Frame:_schedule_airport_auto()
    self:_cancel_airport_auto()
    if not self.settings:get("airport_auto_refresh") then
        return
    end
    if self.screen_id ~= "airport" then return end
    self.airport_auto_task = self:_schedule(600, function()
        self.airport_auto_task = nil
        if self.screen_id == "airport"
                and self.settings:get("airport_auto_refresh") then
            self:_fetch_airport(true)
            self:_schedule_airport_auto()
        end
    end)
end

function Frame:_open_airport()
    self:_cancel_route_query(false)
    self.screen_id = "airport"
    self.airport_view = "list"
    UIManager:setDirty(self, "full")
    self:_fetch_airport(false)
    self:_schedule_airport_auto()
end

-- 取得開始。5分以内のキャッシュがあれば照会しない。
-- キーの有無で方式が決まるため、キーを配置すれば次回取得
-- （キャッシュ切れ、または手動更新）からAirLabs方式になる。
function Frame:_fetch_airport(force)
    if self.closed then return end
    -- 更新では表示中ページの行経路照会を中止する。新しい
    -- 結果の描画で、必要な分だけ再びキューへ入る。
    self:_cancel_route_query(false)
    local iata = self:_airport_iata()
    local key = self:_airport_api_enabled()
        and self:_airlabs_key() or nil
    local mode = key and "airlabs" or "nearby"
    local cached = self.airport_cache[iata]
    if not force and cached and cached.mode == mode
            and os.time() - cached.at < AirLabs.CACHE_SECONDS then
        self.airport_mode = mode
        self.airport_state = "ok"
        UIManager:setDirty(self, "ui")
        return
    end
    if not network_connected() then
        self.airport_mode = mode
        self.airport_state = "offline"
        self.airport_error = "オフライン（Wi-Fi未接続）"
        UIManager:setDirty(self, "ui")
        return
    end
    self.airport_mode = mode
    self.airport_state = "fetching"
    self.airport_error = nil
    UIManager:setDirty(self, "ui")
    self.airport_gen = self.airport_gen + 1
    local gen = self.airport_gen
    -- 取得中表示を描画させてから同期リクエストへ入る。
    self:_schedule(0.5, function()
        if gen ~= self.airport_gen then return end
        local ok, err = pcall(self._fetch_airport_blocking,
            self, gen, iata, mode, key)
        if not ok then
            logger.warn("adsbradar: airport fetch failed:", err)
            if gen == self.airport_gen then
                self.airport_state = "failed"
                self.airport_error = tostring(err)
                UIManager:setDirty(self, "ui")
            end
        end
    end)
end

function Frame:_fetch_airport_blocking(gen, iata, mode, key)
    if mode == "airlabs" then
        local entry = { at = os.time(), mode = mode }
        local any_ok = false
        for _, direction in ipairs({ "arr", "dep" }) do
            if gen ~= self.airport_gen then return end
            local url = AirLabs.build_url(direction, iata, key)
            self.airport_query_count =
                self.airport_query_count + 1
            local body, code, err = https_get(url, nil, 15)
            if gen ~= self.airport_gen then return end
            if body and code == 200 then
                local decoded = Profiles.json_decode(body)
                local flights, parse_err =
                    AirLabs.parse(decoded, direction)
                if flights then
                    entry[direction] = { flights = flights }
                    any_ok = true
                else
                    entry[direction] = { error = parse_err }
                end
            else
                entry[direction] = {
                    error = err or ("HTTP " .. tostring(code)),
                }
            end
        end
        if gen ~= self.airport_gen then return end
        self.airport_cache[iata] = entry
        self.airport_state = any_ok and "ok" or "failed"
        self.airport_error = any_ok and nil
            or (entry.arr and entry.arr.error)
        UIManager:setDirty(self, "ui")
        return
    end
    -- 近傍推定：選択空港を中心にadsb.fiで取得する。
    local airport = self:_airport_by_iata(iata)
    if not airport.lat or not airport.lon then
        self.airport_state = "failed"
        self.airport_error = "空港の座標が分からないため"
            .. "推定できない。空港一覧から選ぶこと。"
        UIManager:setDirty(self, "ui")
        return
    end
    local url = Adsb.build_url(airport.lat, airport.lon,
        AirLabs.NEARBY_RANGE_KM)
    local body, code, err = https_get(url, nil, 15)
    if gen ~= self.airport_gen then return end
    if not body or code ~= 200 then
        self.airport_state = "failed"
        self.airport_error = err or ("HTTP " .. tostring(code))
        UIManager:setDirty(self, "ui")
        return
    end
    local decoded = Profiles.json_decode(body)
    if type(decoded) ~= "table" then
        self.airport_state = "failed"
        self.airport_error = "応答がJSONではない"
        UIManager:setDirty(self, "ui")
        return
    end
    local aircraft = Adsb.filter(decoded, function(lat, lon)
        local dist = Projection.distance_bearing(
            airport.lat, airport.lon, lat, lon)
        return dist
    end, {
        range_km = AirLabs.NEARBY_RANGE_KM,
        show_ground = true,
        interval_s = self:_interval(),
    })
    for _, ac in ipairs(aircraft) do
        local _, bearing = Projection.distance_bearing(
            airport.lat, airport.lon, ac.lat, ac.lon)
        ac.bearing_deg = bearing
    end
    if gen ~= self.airport_gen then return end
    self.airport_cache[iata] = {
        at = os.time(), mode = mode,
        nearby = AirLabs.classify_nearby_list(aircraft),
    }
    self.airport_state = "ok"
    self.airport_error = nil
    UIManager:setDirty(self, "ui")
end

-- 発着表の行タップ。追跡中機体とコールサインが一致すれば
-- 便詳細を開き、無ければ要約ダイアログを出す。
function Frame:_airport_flight_tap(flight)
    local candidates = {
        flight.flight_icao, flight.flight_iata,
        flight.cs_flight_iata,
    }
    for _, cs in ipairs(flight.codeshare_flights or {}) do
        candidates[#candidates + 1] = cs
    end
    for _, ac in ipairs(self.aircraft) do
        local cs = Adsb.clean_callsign(ac.callsign)
        if cs then
            for _, candidate in ipairs(candidates) do
                if candidate and cs:upper() == candidate:upper() then
                    self.selected_hex = ac.hex
                    self.detail_ac = ac
                    self.detail_seen_at =
                        self.fetched_at or os.time()
                    self:_open_flight()
                    return
                end
            end
        end
    end
    -- 異常時刻ガード（定刻から±6時間以上乖離した推定・実績は
    -- 無視する）は要約でも一覧と同じ基準で適用する。
    local function time_line(label, direction, scheduled,
            estimated, actual)
        local parts = {}
        if scheduled then
            parts[#parts + 1] = "予定 "
                .. (AirLabs.time_hhmm(scheduled) or scheduled)
        end
        if estimated and AirLabs.stage_time_ok(
                flight, direction, "estimated") then
            parts[#parts + 1] = "推定 "
                .. (AirLabs.time_hhmm(estimated) or estimated)
        end
        if actual and AirLabs.stage_time_ok(
                flight, direction, "actual") then
            parts[#parts + 1] = "実績 "
                .. (AirLabs.time_hhmm(actual) or actual)
        end
        if #parts == 0 then return nil end
        return label .. "：" .. table.concat(parts, "／")
    end
    local lines = {}
    lines[#lines + 1] = flight.flight_iata or "便名不明"
    if flight.codeshare_flights
            and #flight.codeshare_flights > 0 then
        lines[#lines + 1] = "コードシェア便："
            .. table.concat(flight.codeshare_flights, "、")
    elseif flight.codeshare and flight.cs_flight_iata then
        lines[#lines + 1] = "コードシェア（運航便名 "
            .. flight.cs_flight_iata .. "）"
    end
    lines[#lines + 1] = string.format("%s → %s",
        flight.dep_iata or "?", flight.arr_iata or "?")
    lines[#lines + 1] = "状態：" .. flight.status_ja
        .. (flight.delay_min and flight.delay_min > 0
            and string.format("（遅延 +%d分）",
                math.floor(flight.delay_min)) or "")
    local dep_line = time_line("出発", "dep", flight.dep_time,
        flight.dep_estimated, flight.dep_actual)
    if dep_line then lines[#lines + 1] = dep_line end
    local arr_line = time_line("到着", "arr", flight.arr_time,
        flight.arr_estimated, flight.arr_actual)
    if arr_line then lines[#lines + 1] = arr_line end
    if flight.dep_terminal or flight.dep_gate then
        lines[#lines + 1] = "出発ターミナル／ゲート："
            .. (flight.dep_terminal or "-") .. "／"
            .. (flight.dep_gate or "-")
    end
    if flight.arr_terminal or flight.arr_gate
            or flight.arr_baggage then
        lines[#lines + 1] = "到着ターミナル／ゲート／手荷物："
            .. (flight.arr_terminal or "-") .. "／"
            .. (flight.arr_gate or "-") .. "／"
            .. (flight.arr_baggage or "-")
    end
    UIManager:show(InfoMessage:new{
        text = table.concat(lines, "\n"),
    })
end

-- 近傍推定の行タップ。追跡中機体として便詳細を開く。
function Frame:_airport_nearby_tap(ac)
    self:_cancel_route_query(false)
    local found = false
    for _, other in ipairs(self.aircraft) do
        if other.hex == ac.hex then
            found = true
            break
        end
    end
    if not found then
        self.aircraft[#self.aircraft + 1] = ac
    end
    self.selected_hex = ac.hex
    self.detail_ac = ac
    local cached = self.airport_cache[self:_airport_iata()]
    self.detail_seen_at = cached and cached.at or os.time()
    self.history:append(ac.hex, {
        t = self.detail_seen_at, alt_ft = ac.alt_ft,
        gs_kt = ac.gs_kt, lat = ac.lat, lon = ac.lon,
    })
    self:_open_flight()
end

-- 近傍推定の行に表示する経路文字列。キャッシュに結果が
-- あれば「出発IATA → 到着IATA」（無ければ「経路不明」）、
-- コールサインが無く照会できない場合と、非ブロッキング
-- 照会が使えず行では照会しない場合は「—」、照会待ち・
-- 照会中は「照会中」とする。
function Frame:_nearby_route_text(ac)
    local cs = Route.usable_callsign(ac.callsign)
    if not cs then return "—" end
    local cached = self.route_cache[cs]
    if cached then
        return Route.iata_pair_text(cached.route) or "経路不明"
    end
    if self.nearby_route_unavailable
            or not self:_route_async_available() then
        return "—"
    end
    return "照会中"
end

-- 表示中ページの行経路照会を開始する。照会するのはその
-- ページのコールサインだけであり、1件ずつ順に行う。
-- キャッシュ（便詳細と共有、10分）が新鮮な分は照会しない。
-- オフライン、または非ブロッキング照会が使えない場合は
-- 行では照会せず「—」表示とし、同期リクエストで画面を
-- 止めることはしない（行タップで便詳細を開けば照会する）。
function Frame:_queue_nearby_routes(sig, callsigns)
    self:_cancel_route_query(false)
    self.nearby_route_sig = sig
    local pending = {}
    for _, cs in ipairs(callsigns) do
        if not self:_route_cached(cs) then
            pending[#pending + 1] = cs
        end
    end
    if #pending == 0 then
        self.nearby_route_unavailable = false
        return
    end
    if not network_connected()
            or not self:_route_async_available() then
        self.nearby_route_unavailable = true
        UIManager:setDirty(self, "ui")
        return
    end
    self.nearby_route_unavailable = false
    local queue = { pending = pending, sig = sig }
    self.nearby_route_queue = queue
    self:_nearby_route_next(queue)
end

-- キューの次を1件照会する。結果が届くたびに再描画し、
-- その行から順に経路が埋まる。非ブロッキング照会が
-- 使えないと判明したらキューを止め、残りは「—」とする。
function Frame:_nearby_route_next(queue)
    if self.nearby_route_queue ~= queue or self.closed then
        return
    end
    local cs = table.remove(queue.pending, 1)
    if not cs then
        -- 署名は残し、同じページの再描画で再照会しない。
        self.nearby_route_queue = nil
        return
    end
    if self:_route_cached(cs) then
        self:_nearby_route_next(queue)
        return
    end
    local gen = self.route_gen
    self:_start_route_job(cs, gen, Route.build_url(cs), 0, {
        allow_sync = false,
        on_finish = function(_, status)
            if status == "unavailable" then
                if self.nearby_route_queue == queue then
                    self.nearby_route_queue = nil
                    self.nearby_route_unavailable = true
                end
                UIManager:setDirty(self, "ui")
                return
            end
            UIManager:setDirty(self, "ui")
            -- 軽量モードでは次の照会まで間隔を空ける。
            -- 機能自体は止めない。通常時は従来どおり即時。
            local delay = DeviceLogic.nearby_route_delay(
                self:_light_mode())
            if delay > 0 then
                self:_schedule(delay, function()
                    self:_nearby_route_next(queue)
                end)
            else
                self:_nearby_route_next(queue)
            end
        end,
    })
end

-- 描画中のページが前回と変わっていれば、描画後に行経路
-- 照会を始める。同じページの再描画（5秒ティックや結果
-- 到着時の再描画）では何もしない。
function Frame:_maybe_queue_nearby_routes(iata, cached, displayed)
    local parts = {
        iata, self.airport_direction,
        tostring(self.airport_page), tostring(cached.at),
    }
    local callsigns, seen = {}, {}
    for _, ac in ipairs(displayed) do
        parts[#parts + 1] = tostring(ac.hex) .. ":"
            .. tostring(ac.callsign)
        local cs = Route.usable_callsign(ac.callsign)
        if cs and not seen[cs] then
            seen[cs] = true
            callsigns[#callsigns + 1] = cs
        end
    end
    local sig = table.concat(parts, "|")
    if sig == self.nearby_route_sig then return end
    local direction, page, at =
        self.airport_direction, self.airport_page, cached.at
    self:_schedule(0.1, function()
        -- 開始前にページ・方向・空港・取得結果が変わって
        -- いれば、この開始は捨てる（新しい描画が始める）。
        if self.screen_id ~= "airport"
                or self.airport_view ~= "list"
                or self.airport_direction ~= direction
                or self.airport_page ~= page
                or self:_airport_iata() ~= iata then
            return
        end
        local current = self.airport_cache[iata]
        if not current or current.at ~= at
                or current.mode ~= "nearby" then
            return
        end
        if sig == self.nearby_route_sig then return end
        self:_queue_nearby_routes(sig, callsigns)
    end)
end

-- 空港タブ（発着表／近傍推定）。上部は空港名と操作ボタン
-- だけとし、一覧はタイトル行付きの表で表示する。推定表示や
-- APIについての注意書き、取得時刻・照会回数は画面下部
-- （下部タブの直上）へまとめる。
function Frame:_paint_airport(bb, L)
    if self.airport_view == "select" then
        self:_paint_airport_select(bb, L)
        return
    end
    local scale = L.scale
    local iata = self:_airport_iata()
    local name = self:_airport_name(iata)
    local y = self:_header(bb, L,
        "空港発着：" .. iata .. (name and (" " .. name) or ""))
    local cached = self.airport_cache[iata]
    local mode = cached and cached.mode or self.airport_mode
        or ((self:_airport_api_enabled()
            and self:_airlabs_key()) and "airlabs" or "nearby")
    -- 操作ボタン列。
    local btn_h = math.floor(56 * scale)
    local x = L.margin
    local function control(label, w, filled, action)
        self:_draw_button(bb, L, {
            x = x, y = y, w = math.floor(w * scale), h = btn_h,
        }, label, filled, action, math.floor(18 * scale))
        x = x + math.floor((w + 14) * scale)
    end
    control("空港を選ぶ", 230, false, function()
        self:_cancel_route_query(false)
        self.airport_view = "select"
        self.airport_select_page = 1
        UIManager:setDirty(self, "full")
    end)
    control("IATA入力", 190, false, function()
        self:_airport_iata_dialog()
    end)
    control("到着", 140, self.airport_direction == "arr",
        function()
            self:_cancel_route_query(false)
            self.airport_direction = "arr"
            self.airport_page = 1
            UIManager:setDirty(self, "full")
        end)
    control("出発", 140, self.airport_direction == "dep",
        function()
            self:_cancel_route_query(false)
            self.airport_direction = "dep"
            self.airport_page = 1
            UIManager:setDirty(self, "full")
        end)
    if mode == "nearby" then
        control("地上", 140, self.airport_direction == "ground",
            function()
                self:_cancel_route_query(false)
                self.airport_direction = "ground"
                self.airport_page = 1
                UIManager:setDirty(self, "full")
            end)
    elseif self.airport_direction == "ground" then
        self.airport_direction = "arr"
    end
    local update_w = math.floor(170 * scale)
    local update_x = L.w - L.margin - update_w
    -- AirLabs方式の出典・取得時刻・照会回数は、画面下部では
    -- 下部タブと重なるため、「更新」ボタンの左横へ小さく出す。
    if mode == "airlabs" then
        local fetched = cached and string.format(
            "取得 %s", os.date("%H:%M:%S", cached.at))
            or "未取得"
        local status = string.format(
            "出典: AirLabs　%s　照会 %d回",
            fetched, self.airport_query_count)
        local status_size = math.floor(15 * scale)
        local status_w = text_dimen(status, status_size,
            false).w
        local avail_w = update_x - math.floor(14 * scale) - x
        if status_w > avail_w then
            status = string.format("AirLabs %s 照会%d回",
                fetched, self.airport_query_count)
            status_w = text_dimen(status, status_size, false).w
        end
        if status_w <= avail_w then
            draw_text(bb, status,
                update_x - math.floor(14 * scale) - status_w,
                y + math.floor(16 * scale),
                status_size, false, DARK_GRAY)
        end
    end
    self:_draw_button(bb, L, {
        x = update_x, y = y,
        w = update_w, h = btn_h,
    }, "更新", false, function()
        self:_fetch_airport(true)
    end, math.floor(18 * scale))
    y = y + btn_h + math.floor(18 * scale)

    -- 下部の注意書き（方式の説明、取得時刻、照会回数など）。
    local note_lines = {}
    if self.notice then
        note_lines[#note_lines + 1] = {
            text = self.notice, bold = false, color = DARK_GRAY,
        }
    end
    if mode == "nearby" then
        local api_off = self:_airlabs_key() ~= nil
            and not self:_airport_api_enabled()
        note_lines[#note_lines + 1] = {
            text = (api_off and "推定表示（API利用OFF）"
                or "推定表示（APIキー未設定）")
                .. "：adsb.fi近傍推定。時刻表・遅延は分からない。",
            bold = true, color = BLACK,
        }
        note_lines[#note_lines + 1] = {
            text = api_off
                and "設定で「AirLabs API を使う」をONにすると"
                    .. "発着表になる。"
                or "airlabs.coで無料キーを取得し、"
                    .. "koreader/settings/adsbradar/"
                    .. "airlabs_key.txt へ置くと発着表になる。",
            bold = false, color = DARK_GRAY,
        }
    end
    -- AirLabs方式の出典・取得時刻・照会回数は上部の
    -- 「更新」ボタン左横へ移したため、下部には残さない。
    local has_cache = cached ~= nil
    if (self.airport_state == "offline"
            or self.airport_state == "failed") and has_cache then
        note_lines[#note_lines + 1] = {
            text = "更新失敗（前回結果を表示）："
                .. tostring(self.airport_error or "不明"),
            bold = false, color = DARK_GRAY,
        }
    end
    -- 行間は文字の実寸から求める（固定値では実機の文字高が
    -- 行間を超え、最下行が下部タブの上枠線へ重なった）。
    local note_size = math.floor(16 * scale)
    local note_text_h = text_dimen("あ", note_size, false).h
    local note_line_h = math.max(math.floor(26 * scale),
        note_text_h + math.floor(8 * scale))
    local notes_h = #note_lines * note_line_h
        + math.floor(10 * scale)
    -- 下部タブの上枠線と重ならないよう、注意書き全体を
    -- タブの上へ十分な余白を空けて置く。
    local notes_top = L.content_h - notes_h
        - math.floor(24 * scale)
    local function draw_notes()
        if #note_lines == 0 then return end
        bb:paintRect(L.margin, notes_top,
            L.w - 2 * L.margin, 1, GRAY)
        local note_y = notes_top + math.floor(8 * scale)
        for _, line in ipairs(note_lines) do
            draw_cell(bb, line.text, L.margin, note_y,
                L.w - 2 * L.margin,
                note_size, line.bold, line.color)
            note_y = note_y + note_line_h
        end
    end

    -- 表の列定義。幅は表全体に対する割合で持ち、解像度が
    -- 変わっても相対配置を保つ。
    local columns
    if mode == "nearby" then
        columns = {
            { label = "便名", frac = 0.22 },
            { label = "経路", frac = 0.24 },
            { label = "距離", frac = 0.16 },
            { label = "高度", frac = 0.19 },
            { label = "速度", frac = 0.19 },
        }
    elseif self.airport_direction == "arr" then
        -- 時刻併記「21:38->23:11」と集約便名
        -- 「JQ16 (+他3便)」が省略なしで収まる配分。
        columns = {
            { label = "時刻", frac = 0.20 },
            { label = "便名", frac = 0.20 },
            { label = "出発地", frac = 0.24 },
            { label = "状態", frac = 0.18 },
            { label = "T・G・手荷物", frac = 0.18 },
        }
    else
        columns = {
            { label = "時刻", frac = 0.20 },
            { label = "便名", frac = 0.20 },
            { label = "行先", frac = 0.24 },
            { label = "状態", frac = 0.18 },
            { label = "T・ゲート", frac = 0.18 },
        }
    end
    local table_x = L.margin
    local table_w = L.w - 2 * L.margin
    local col_x = table_x
    for i, col in ipairs(columns) do
        col.x = col_x
        if i == #columns then
            col.w = table_x + table_w - col_x
        else
            col.w = math.floor(table_w * col.frac)
        end
        col_x = col_x + col.w
    end
    local cell_pad = math.floor(12 * scale)
    -- タイトル行は、文字の実寸に対して上下へ十分な余白を
    -- 取れる高さにする（実機で文字下端が直下の区切り線と
    -- 重なったため）。最低でも54px相当とし、文字高＋12px
    -- 相当を下回らない。行数はこの高さから逆算するため、
    -- ページ送り・注意書きとは重ならない。
    local header_size = math.floor(17 * scale)
    local header_text_h = text_dimen("時刻", header_size,
        true).h
    local header_h = math.max(math.floor(54 * scale),
        header_text_h + math.floor(12 * scale))
    local row_h = math.floor(48 * scale)
    local table_top = y
    local rows_top = table_top + header_h
    -- ページ送りは注意書きの直上に置く。タップ領域が
    -- 窮屈にならないよう高さを確保し、上下に余白を取る。
    local pager_h = math.floor(72 * scale)
    local pager_y = notes_top - pager_h
        - math.floor(12 * scale)
    local rows_bottom = pager_y - math.floor(12 * scale)
    local per_page = math.max(1,
        math.floor((rows_bottom - rows_top) / row_h))

    -- 一覧本体と、表示できない場合の文言。
    local items, message
    if self.airport_state == "fetching" then
        message = "取得中…"
    elseif (self.airport_state == "offline"
            or self.airport_state == "failed")
            and not has_cache then
        message = "取得できない："
            .. tostring(self.airport_error or "不明")
    elseif not has_cache then
        message = "まだ取得していない。"
    elseif mode == "airlabs" then
        local entry = cached[self.airport_direction]
        if entry and entry.error then
            message = "取得できない：" .. entry.error
        elseif entry and self:_airport_codeshare_aggregate() then
            items = AirLabs.aggregate_codeshares(
                entry.flights, self.airport_direction)
        else
            items = entry and entry.flights or {}
        end
    else
        items = cached.nearby
            and cached.nearby[self.airport_direction] or {}
    end
    if items and mode == "airlabs" then
        -- 現在時刻の10分前を基準に、直前10分以内と未来の便を
        -- 実効時刻順で先頭へ、10分より前の便を末尾へ回す
        -- （設定ONでは過去便を非表示）。集約済みの場合は
        -- 代表便の実効時刻で判定される。
        items = AirLabs.order_flights(items,
            self.airport_direction, os.time(),
            self:_airport_hide_past())
    end
    if items and #items == 0 then
        message = mode == "airlabs"
            and "対象の便がない（取得範囲は現在時刻周辺）。"
            or "対象の機体がない。"
        items = nil
    end

    local pages, first, displayed_count = 1, 1, 0
    if items then
        pages = math.max(1, math.ceil(#items / per_page))
        if self.airport_page > pages then
            self.airport_page = pages
        end
        first = (self.airport_page - 1) * per_page + 1
        displayed_count = math.min(per_page, #items - first + 1)
        if mode == "nearby" then
            local displayed = {}
            for i = first, first + displayed_count - 1 do
                displayed[#displayed + 1] = items[i]
            end
            self:_maybe_queue_nearby_routes(
                iata, cached, displayed)
        end
    end

    -- タイトル行。どのページでも表の先頭に固定する。
    bb:paintRect(table_x, table_top, table_w, header_h,
        LIGHT_GRAY)
    bb:paintRect(table_x, table_top, table_w, 2, BLACK)
    bb:paintRect(table_x, rows_top - 2, table_w, 2, BLACK)
    local table_h = header_h
        + math.max(displayed_count, 1) * row_h
    for _, col in ipairs(columns) do
        bb:paintRect(col.x, table_top, 1, table_h, GRAY)
    end
    bb:paintRect(table_x + table_w - 1, table_top, 1,
        table_h, GRAY)
    for _, col in ipairs(columns) do
        -- タイトル文字は上下の枠線・区切り線から余白を空けて
        -- 垂直方向の中央に置く（文字実寸から座標を求める）。
        local label_h = text_dimen(col.label, header_size,
            true).h
        local label_y = table_top
            + math.floor((header_h - label_h) / 2)
        draw_cell(bb, col.label, col.x + cell_pad,
            label_y, col.w - 2 * cell_pad,
            header_size, true, BLACK)
    end

    if message then
        draw_cell(bb, message, table_x + cell_pad,
            rows_top + math.floor(6 * scale),
            table_w - 2 * cell_pad,
            math.floor(19 * scale), false, DARK_GRAY)
        bb:paintRect(table_x, rows_top + row_h - 1,
            table_w, 1, GRAY)
        draw_notes()
        return
    end

    local row_size = math.floor(18 * scale)
    local function cell(col, text, text_y, bold, color)
        draw_cell(bb, text, col.x + cell_pad, text_y,
            col.w - 2 * cell_pad, row_size, bold, color)
    end
    local row_y = rows_top
    for i = first, first + displayed_count - 1 do
        local item = items[i]
        local rect = {
            x = table_x, y = row_y, w = table_w, h = row_h,
        }
        -- セルの文字は行の中でほんの少し上へ寄せる。
        local text_y = row_y + math.floor(4 * scale)
        if mode == "airlabs" then
            local flight = item
            self:_add_button(rect, function()
                self:_airport_flight_tap(flight)
            end)
            cell(columns[1],
                AirLabs.time_pair_text(
                    flight, self.airport_direction),
                text_y, true, BLACK)
            cell(columns[2], AirLabs.flight_label(flight),
                text_y, false, BLACK)
            local other = flight.other_iata or "?"
            cell(columns[3],
                AirLabs.counterpart_text(
                    other, self:_airport_name(other)),
                text_y, false, BLACK)
            local status_text = flight.status_ja
            local status_bold = false
            if flight.delay_min and flight.delay_min > 0 then
                status_text = string.format("遅延 +%d分",
                    math.floor(flight.delay_min))
                status_bold = true
            elseif flight.delay_min == 0
                    and flight.status == "scheduled" then
                status_text = "定刻"
            elseif flight.status == "cancelled" then
                status_bold = true
            end
            if AirLabs.delay_badge(flight) then
                -- 30分以上の遅延は反転バッジで強調する。
                -- ダークモードでは前景・背景が入れ替わり、
                -- 白地に黒文字になる。
                local badge_w = text_dimen(status_text,
                    row_size, true).w
                    + math.floor(20 * scale)
                bb:paintRect(
                    columns[4].x + math.floor(6 * scale),
                    row_y + math.floor(5 * scale),
                    badge_w, row_h - math.floor(10 * scale),
                    BLACK)
                draw_cell(bb, status_text,
                    columns[4].x + math.floor(16 * scale),
                    text_y, columns[4].w
                        - math.floor(22 * scale),
                    row_size, true, WHITE)
            else
                cell(columns[4], status_text, text_y,
                    status_bold, BLACK)
            end
            local gate_text = AirLabs.terminal_gate_text(
                flight, self.airport_direction)
            if gate_text ~= "" then
                -- 薄いグレーはE-Inkで読みにくいため黒で描く。
                cell(columns[5], gate_text, text_y,
                    false, BLACK)
            end
        else
            local ac = item
            self:_add_button(rect, function()
                self:_airport_nearby_tap(ac)
            end)
            local label = Adsb.clean_callsign(ac.callsign)
                or ac.registration or ac.hex
            cell(columns[1], label, text_y, true, BLACK)
            cell(columns[2], self:_nearby_route_text(ac),
                text_y, false, BLACK)
            cell(columns[3],
                string.format("%.1f km", ac.dist_km),
                text_y, false, BLACK)
            cell(columns[4],
                ac.alt_ft and string.format("%d ft",
                    math.floor(ac.alt_ft + 0.5)) or "高度不明",
                text_y, false, BLACK)
            cell(columns[5],
                ac.gs_kt and string.format("%d kt",
                    math.floor(ac.gs_kt + 0.5)) or "速度不明",
                text_y, false, BLACK)
        end
        -- ゼブラストライプは使わず、白地に1pxの区切り線だけ。
        bb:paintRect(table_x, row_y + row_h - 1,
            table_w, 1, GRAY)
        row_y = row_y + row_h
    end
    if pages > 1 then
        self:_paint_pager(bb, L, self.airport_page, pages,
            function(page)
                self:_cancel_route_query(false)
                self.airport_page = page
                UIManager:setDirty(self, "full")
            end, pager_y, pager_h)
    end
    draw_notes()
end
function Frame:_paint_airport_select(bb, L)
    local scale = L.scale
    local y = self:_header(bb, L, "空港を選ぶ")
    y = self:_paint_notice(bb, L, y)
    local btn_h = math.floor(56 * scale)
    self:_draw_button(bb, L, {
        x = L.margin, y = y,
        w = math.floor(260 * scale), h = btn_h,
    }, "検索", false, function()
        self:_airport_search_dialog()
    end, math.floor(18 * scale))
    if self.airport_search then
        self:_draw_button(bb, L, {
            x = L.margin + math.floor(280 * scale), y = y,
            w = math.floor(300 * scale), h = btn_h,
        }, "絞り込み解除", false, function()
            self.airport_search = nil
            self.airport_select_page = 1
            UIManager:setDirty(self, "full")
        end, math.floor(18 * scale))
        draw_fit(bb, "検索：" .. self.airport_search,
            L.margin + math.floor(610 * scale),
            y + math.floor(12 * scale),
            L.w - 2 * L.margin - math.floor(610 * scale),
            math.floor(17 * scale), false, DARK_GRAY)
    end
    y = y + btn_h + math.floor(20 * scale)
    if not self.airports then
        draw_fit(bb,
            "空港データ未配置のため主要空港のみ表示する。"
            .. "IATA入力では任意の空港を指定できる。",
            L.margin, y, L.w - 2 * L.margin,
            math.floor(16 * scale), false, DARK_GRAY)
        y = y + math.floor(36 * scale)
    end
    local choices = self:_airport_choices(self.airport_search)
    if #choices == 0 then
        draw_text(bb, "該当する空港がない。", L.margin,
            y + math.floor(12 * scale),
            math.floor(19 * scale), false, DARK_GRAY)
    end
    local row_h = math.floor(58 * scale)
    local rows_bottom = L.content_h - math.floor(176 * scale)
    local per_page = math.max(1,
        math.floor((rows_bottom - y) / row_h))
    local pages = math.max(1, math.ceil(#choices / per_page))
    if self.airport_select_page > pages then
        self.airport_select_page = pages
    end
    local first = (self.airport_select_page - 1) * per_page + 1
    local current = self:_airport_iata()
    for i = first, math.min(#choices, first + per_page - 1) do
        local airport = choices[i]
        local rect = {
            x = L.margin, y = y,
            w = L.w - 2 * L.margin, h = row_h,
        }
        local code = airport.iata
        self:_add_button(rect, function()
            self:_select_airport(code)
        end)
        local label = string.format("%s%s  %s%s",
            code == current and "● " or "", code,
            airport.name or "",
            airport.municipality
                and ("（" .. airport.municipality .. "）") or "")
        draw_fit(bb, label,
            L.margin + math.floor(16 * scale),
            y + math.floor(8 * scale),
            L.w - 2 * L.margin - math.floor(32 * scale),
            math.floor(19 * scale), code == current, BLACK)
        bb:paintRect(L.margin,
            y + row_h - math.floor(8 * scale),
            L.w - 2 * L.margin, 1, LIGHT_GRAY)
        y = y + row_h
    end
    if pages > 1 then
        self:_paint_pager(bb, L, self.airport_select_page, pages,
            function(page)
                self.airport_select_page = page
                UIManager:setDirty(self, "full")
            end)
    end
    self:_draw_button(bb, L, {
        x = L.margin,
        y = L.content_h - math.floor(96 * scale),
        w = math.floor(260 * scale),
        h = math.floor(68 * scale),
    }, "発着表へ戻る", false, function()
        self.airport_view = "list"
        UIManager:setDirty(self, "full")
    end)
end

--------------------------------------------------------------------------
-- セレクタ／プロファイル画面
--------------------------------------------------------------------------

function Frame:_paint_selector(bb, L)
    local y = self:_header(bb, L, "空域を選ぶ")
    y = self:_paint_notice(bb, L, y)
    local row_h = math.floor(92 * L.scale)
    local profiles = Profiles.all(self.profile_state)
    local per_page = math.max(1,
        math.floor((L.content_h - y) / row_h))
    self.selector_page = self.selector_page or 1
    local pages = math.max(1, math.ceil(#profiles / per_page))
    if self.selector_page > pages then
        self.selector_page = pages
    end
    local first = (self.selector_page - 1) * per_page + 1
    for i = first, math.min(#profiles, first + per_page - 1) do
        local p = profiles[i]
        local rect = {
            x = L.margin, y = y,
            w = L.w - 2 * L.margin, h = row_h - math.floor(10 * L.scale),
        }
        local current = p.id == self.profile_state.current_id
        local have, total = self:_profile_map_state(
            p, p.default_range_km)
        local label = string.format("%s%s  %.4f, %.4f  %dkm  地図 %d/%d",
            current and "● " or "", p.name, p.lat, p.lon,
            p.default_range_km, have, total)
        self:_draw_button(bb, L, rect, label, current,
            function() self:_select_profile(p.id, true) end,
            math.floor(19 * L.scale))
        y = y + row_h
    end
    if pages > 1 then
        self:_paint_pager(bb, L, self.selector_page, pages,
            function(page)
                self.selector_page = page
                UIManager:setDirty(self, "full")
            end)
    end
end

-- ページ送り。pager_yを指定した場合はその位置へ描く
-- （空港タブでは下部の注意書きの直上に置くため）。
function Frame:_paint_pager(bb, L, page, pages, on_page,
        pager_y, pager_h)
    local btn_h = pager_h or math.floor(64 * L.scale)
    local y = pager_y
        or (L.content_h - btn_h - math.floor(16 * L.scale))
    local btn_w = math.floor(220 * L.scale)
    if page > 1 then
        self:_draw_button(bb, L,
            { x = L.margin, y = y, w = btn_w, h = btn_h },
            "前へ", false, function() on_page(page - 1) end)
    end
    -- ページ表示はボタンと同じ高さの中央へ実寸で揃える。
    local page_size = math.floor(26 * L.scale)
    local page_dimen = text_dimen(
        page .. " / " .. pages, page_size, false)
    draw_text_centered(bb, page .. " / " .. pages, L.w / 2,
        y + math.floor((btn_h - page_dimen.h) / 2),
        page_size, false, DARK_GRAY)
    if page < pages then
        self:_draw_button(bb, L,
            { x = L.w - L.margin - btn_w, y = y, w = btn_w, h = btn_h },
            "次へ", false, function() on_page(page + 1) end)
    end
end

function Frame:_paint_profiles(bb, L)
    local y = self:_header(bb, L, "空域プロファイル")
    y = self:_paint_notice(bb, L, y)
    local scale = L.scale
    local add_rect = {
        x = L.margin, y = y,
        w = L.w - 2 * L.margin, h = math.floor(68 * scale),
    }
    self:_draw_button(bb, L, add_rect, "＋ 任意座標で新規作成",
        false, function() self:_edit_profile_dialog(nil) end)
    y = y + math.floor(88 * scale)
    local row_h = math.floor(104 * scale)
    local profiles = Profiles.all(self.profile_state)
    local per_page = math.max(1,
        math.floor((L.content_h - y - math.floor(90 * scale)) / row_h))
    self.profiles_page = self.profiles_page or 1
    local pages = math.max(1, math.ceil(#profiles / per_page))
    if self.profiles_page > pages then
        self.profiles_page = pages
    end
    local first = (self.profiles_page - 1) * per_page + 1
    local action_w = math.floor(150 * scale)
    for i = first, math.min(#profiles, first + per_page - 1) do
        local p = profiles[i]
        local is_default = p.id == self.profile_state.default_id
        local label = string.format("%s%s（%.4f, %.4f）%dkm%s",
            p.name, p.kind == "builtin" and "［組み込み］" or "",
            p.lat, p.lon, p.default_range_km,
            is_default and "  ★起動時" or "")
        draw_fit(bb, label, L.margin, y,
            L.w - 2 * L.margin, math.floor(19 * scale), true, BLACK)
        local btn_y = y + math.floor(42 * scale)
        local btn_h = math.floor(54 * scale)
        local actions = {
            { label = "選択", fn = function()
                self:_select_profile(p.id, true) end },
            { label = "複製", fn = function()
                self:_duplicate_profile(p) end },
            { label = "起動時", fn = function()
                self.profile_state.default_id = p.id
                self:_save_profiles()
                UIManager:setDirty(self, "full")
            end },
        }
        if p.kind == "user" then
            actions[#actions + 1] = { label = "編集", fn = function()
                self:_edit_profile_dialog(p) end }
            actions[#actions + 1] = { label = "削除", fn = function()
                self:_confirm_delete_profile(p) end }
        end
        for j, action in ipairs(actions) do
            self:_draw_button(bb, L, {
                x = L.margin + (j - 1)
                    * (action_w + math.floor(14 * scale)),
                y = btn_y, w = action_w, h = btn_h,
            }, action.label, false, action.fn,
                math.floor(18 * scale))
        end
        y = y + row_h
    end
    if pages > 1 then
        self:_paint_pager(bb, L, self.profiles_page, pages,
            function(page)
                self.profiles_page = page
                UIManager:setDirty(self, "full")
            end)
    end
end

function Frame:_duplicate_profile(p)
    if #Profiles.all(self.profile_state) >= Profiles.MAX_PROFILES then
        UIManager:show(InfoMessage:new{
            text = "プロファイル数の上限（32件）に達している。",
        })
        return
    end
    local ids = {}
    for _, q in ipairs(Profiles.all(self.profile_state)) do
        ids[q.id] = true
    end
    local copy = {
        id = Profiles.new_user_id(ids, os.time()),
        name = p.name .. "（複製）",
        lat = p.lat, lon = p.lon,
        default_range_km = p.default_range_km,
        kind = "user",
    }
    self.profile_state.user_profiles[
        #self.profile_state.user_profiles + 1] = copy
    self:_save_profiles()
    self:_set_notice("複製した: " .. copy.name)
    UIManager:setDirty(self, "full")
end

function Frame:_confirm_delete_profile(p)
    local dialog
    dialog = ConfirmBox:new{
        text = "プロファイル「" .. p.name .. "」を削除する。"
            .. "背景キャッシュも削除される（共有タイルは残る）。",
        ok_text = "削除する",
        cancel_text = "やめる",
        ok_callback = function()
            UIManager:close(dialog)
            local kept = {}
            for _, q in ipairs(self.profile_state.user_profiles) do
                if q.id ~= p.id then kept[#kept + 1] = q end
            end
            self.profile_state.user_profiles = kept
            if self.profile_state.current_id == p.id then
                self.profile_state.current_id =
                    Profiles.BUILTINS[1].id
            end
            if self.profile_state.default_id == p.id then
                self.profile_state.default_id =
                    Profiles.BUILTINS[1].id
            end
            self:_save_profiles()
            self:_invalidate_backgrounds()
            self:_set_notice("削除した: " .. p.name)
            UIManager:setDirty(self, "full")
        end,
        cancel_callback = function() UIManager:close(dialog) end,
    }
    UIManager:show(dialog)
end

-- 順次編集：名称→緯度→経度→レンジ。
-- existing=nilの場合は新しいユーザー作成プロファイルを作る。
function Frame:_edit_profile_dialog(existing)
    if not existing
            and #Profiles.all(self.profile_state)
                >= Profiles.MAX_PROFILES then
        UIManager:show(InfoMessage:new{
            text = "プロファイル数の上限（32件）に達している。",
        })
        return
    end
    local draft = {
        name = existing and existing.name or "",
        lat = existing and tostring(existing.lat) or "",
        lon = existing and tostring(existing.lon) or "",
        range_km = existing
            and tostring(existing.default_range_km) or "50",
    }
    local steps = {
        { key = "name", title = "名称", hint = "例: 自宅周辺" },
        { key = "lat", title = "緯度（10進度）",
          hint = "例: 34.144528" },
        { key = "lon", title = "経度（10進度）",
          hint = "例: 135.406139" },
        { key = "range_km", title = "既定レンジ（km）",
          hint = "10 / 30 / 50 / 100 / 200" },
    }
    local function step(i)
        if i > #steps then
            self:_save_edited_profile(existing, draft)
            return
        end
        local s = steps[i]
        local dialog
        dialog = InputDialog:new{
            title = s.title,
            input = draft[s.key],
            input_hint = s.hint,
            buttons = { {
                { text = "キャンセル",
                  callback = function()
                      UIManager:close(dialog)
                  end },
                { text = i < #steps and "次へ" or "保存",
                  callback = function()
                      draft[s.key] = dialog:getInputText()
                      UIManager:close(dialog)
                      step(i + 1)
                  end },
            } },
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end
    step(1)
end

function Frame:_save_edited_profile(existing, draft)
    local valid, reason = Profiles.validate(
        draft.name, draft.lat, draft.lon, draft.range_km)
    if not valid then
        UIManager:show(InfoMessage:new{
            text = "保存できない: " .. reason,
        })
        return
    end
    if existing then
        for _, p in ipairs(self.profile_state.user_profiles) do
            if p.id == existing.id then
                p.name = valid.name
                p.lat = valid.lat
                p.lon = valid.lon
                p.default_range_km = valid.default_range_km
            end
        end
        self:_set_notice("更新した: " .. valid.name)
        -- 中心が移動した可能性がある：背景は中心をキーとするため、
        -- 古いものは単に一致しなくなるが、いずれにせよ削除する。
        self:_invalidate_backgrounds()
        if self.profile_state.current_id == existing.id then
            self.range_km = valid.default_range_km
            self.generation = self.generation + 1
        end
    else
        local ids = {}
        for _, q in ipairs(Profiles.all(self.profile_state)) do
            ids[q.id] = true
        end
        valid.id = Profiles.new_user_id(ids, os.time())
        valid.kind = "user"
        self.profile_state.user_profiles[
            #self.profile_state.user_profiles + 1] = valid
        self:_set_notice("作成した: " .. valid.name)
    end
    self:_save_profiles()
    UIManager:setDirty(self, "full")
end

--------------------------------------------------------------------------
-- 設定／情報画面
--------------------------------------------------------------------------

local function cycle_value(current, choices)
    for i, v in ipairs(choices) do
        if v == current then
            return choices[i % #choices + 1]
        end
    end
    return choices[1]
end

local LAYER_LABEL = { auto = "自動", on = "ON", off = "OFF" }
local POWER_LABEL = {
    mains = "常時給電", battery = "電池",
    auto = "自動（充電で切替）",
}

function Frame:_settings_rows()
    local st = self.settings
    local light = self:_light_mode()
    local rows = {}
    local function section(text, page_break)
        rows[#rows + 1] = {
            section = text, page_break_before = page_break,
        }
    end
    local function row(label, value, action, kind)
        rows[#rows + 1] = {
            label = label, value = value, action = action,
            kind = kind,
        }
    end
    section("空域")
    row("　プロファイル一覧・追加・編集", "開く", function()
        self.screen_id = "profiles"
        UIManager:setDirty(self, "full")
    end)
    row("　レンジ変更を既定値へ書き戻す",
        st:get("write_back_range") and "ON" or "OFF", function()
            st:set("write_back_range",
                not st:get("write_back_range"))
            UIManager:setDirty(self, "full")
        end)
    section("表示")
    row("　ダークモード",
        st:get("dark_mode") and "ON" or "OFF", function()
            local dark = not st:get("dark_mode")
            st:set("dark_mode", dark)
            apply_palette(dark)
            -- 背景のオフスクリーンは旧パレットで焼かれている
            -- ため捨てる。スパンは階調値のまま描画時に
            -- 読み替えるので、背景の再生成は不要である。
            if self.bg and self.bg.bb then
                if self.bg.bb.free then
                    pcall(function() self.bg.bb:free() end)
                end
                self.bg.bb = nil
            end
            UIManager:setDirty(self, "full")
        end)
    local max_labels = st:get("max_labels") or 20
    local label_cap = DeviceLogic.label_cap(max_labels, light)
    row("　ラベル最大数",
        label_cap < max_labels
            and string.format("%d（軽量%d）",
                max_labels, label_cap)
            or tostring(max_labels),
        function()
            st:set("max_labels", cycle_value(
                st:get("max_labels"), { 0, 10, 20, 30 }))
            UIManager:setDirty(self, "full")
        end)
    row("　地上機を表示",
        st:get("show_ground") and "ON" or "OFF", function()
            st:set("show_ground", not st:get("show_ground"))
            self:_fetch_now()
            UIManager:setDirty(self, "full")
        end)
    row("　単位",
        st:get("units") == "metric" and "m・km/h" or "ft・kt",
        function()
            st:set("units", cycle_value(
                st:get("units"), { "ftkt", "metric" }))
            UIManager:setDirty(self, "full")
        end)
    local layer_rows = {
        { "layer_water", "　　海岸線・水域" },
        { "layer_admin", "　　行政界" },
        { "layer_road", "　　道路" },
        { "layer_rail", "　　鉄道" },
        { "layer_river", "　　河川" },
    }
    for _, lr in ipairs(layer_rows) do
        local key = lr[1]
        row(lr[2], LAYER_LABEL[st:get(key)] or "自動", function()
            st:set(key, cycle_value(
                st:get(key), { "auto", "on", "off" }))
            self:_free_bg()
            self.bg_state = "none"
            UIManager:setDirty(self, "full")
        end)
    end
    -- 設定は3ページ構成とする（1/3空域・表示、2/3取得・電源、
    -- 3/3地図・キャッシュ・情報）。項目過多による文字の
    -- 縮小を避けるため、章ごとに改ページする。
    section("取得・電源", true)
    local function interval_value(setting_s, mode)
        local effective = DeviceLogic.polling_interval(
            setting_s, mode, light)
        if effective > setting_s then
            return string.format("%d秒（軽量%d秒）",
                setting_s, effective)
        end
        return setting_s .. "秒"
    end
    row("　取得間隔（常時給電）",
        interval_value(st:get("interval_mains") or 20,
            "mains"), function()
            st:set("interval_mains", cycle_value(
                st:get("interval_mains"), Adsb.INTERVALS))
            UIManager:setDirty(self, "full")
        end)
    row("　取得間隔（電池）",
        interval_value(st:get("interval_battery") or 60,
            "battery"), function()
            st:set("interval_battery", cycle_value(
                st:get("interval_battery"), Adsb.INTERVALS))
            UIManager:setDirty(self, "full")
        end)
    row("　電源モード", POWER_LABEL[st:get("power_mode")],
        function()
            st:set("power_mode", cycle_value(
                st:get("power_mode"),
                { "auto", "mains", "battery" }))
            self:_sync_keep_awake()
            UIManager:setDirty(self, "full")
        end)
    -- 軽量モード：自動（既定、低解像度端末で有効）／ON／OFF。
    -- 手動設定は自動判定に優先し、値は保存される。切替時は
    -- 背景キャッシュのキーが変わるため作り直し、取得間隔と
    -- 高度履歴の上限もその場で反映する。
    row("　軽量モード",
        DeviceLogic.setting_label(self:_light_setting(), light),
        function()
            st:set("light_mode", cycle_value(
                self:_light_setting(),
                { "auto", "on", "off" }))
            self._device_info_cache = nil
            self.history:set_max_points(
                DeviceLogic.history_max_points(
                    self:_light_mode()))
            self:_free_bg()
            self.bg_state = "none"
            self:_ensure_background()
            self:_schedule_poll(self:_interval())
            UIManager:setDirty(self, "full")
        end)
    -- 明るさは端末全体の設定のため保存せず、実値を表示して
    -- その場で変える。行の左側で暗く、右側で明るくする。
    local fl = frontlight_state()
    row("　明るさ",
        fl and (fl.percent .. "%") or "利用不可",
        fl and function(x, _, rect)
            local dir = 1
            if x and rect and x < rect.x + rect.w / 2 then
                dir = -1
            end
            frontlight_adjust(dir)
            UIManager:setDirty(self, "full")
        end or nil, "brightness")
    row("　AirLabs API を使う",
        self:_airport_api_enabled() and "ON" or "OFF",
        function()
            st:set("airport_api_enabled",
                not self:_airport_api_enabled())
            UIManager:setDirty(self, "full")
        end)
    row("　　AirLabsキー",
        self:_airlabs_key() and "設定済み" or "未設定",
        function()
            UIManager:show(InfoMessage:new{
                text = "airlabs.coで無料キーを取得し、"
                    .. "koreader/settings/adsbradar/"
                    .. "airlabs_key.txt へキーだけを書いて"
                    .. "配置すること。キー未設定の間と、"
                    .. "「AirLabs API を使う」がOFFの間は、"
                    .. "空港タブがadsb.fi近傍推定で表示され、"
                    .. "AirLabsへは照会しない。",
            })
        end)
    row("　　コードシェア便を集約",
        self:_airport_codeshare_aggregate() and "ON" or "OFF",
        function()
            st:set("airport_codeshare_aggregate",
                not self:_airport_codeshare_aggregate())
            UIManager:setDirty(self, "full")
        end)
    row("　　10分以上前の過去便を非表示",
        self:_airport_hide_past() and "ON" or "OFF",
        function()
            st:set("airport_hide_past",
                not self:_airport_hide_past())
            UIManager:setDirty(self, "full")
        end)
    row("　空港発着の自動更新（10分ごと）",
        st:get("airport_auto_refresh") and "ON" or "OFF",
        function()
            st:set("airport_auto_refresh",
                not st:get("airport_auto_refresh"))
            self:_schedule_airport_auto()
            UIManager:setDirty(self, "full")
        end)
    section("地図・キャッシュ", true)
    if self.map_update then
        local mu = self.map_update
        local current = mu.tiles[math.min(mu.index + 1,
            #mu.tiles)]
        row(string.format("　更新中 %s %d／%d枚（失敗%d、%.1fMB）",
            current and current.profile_name or "",
            mu.index, #mu.tiles, mu.failures,
            mu.downloaded_bytes / 1048576), "中止", function()
                mu.cancelled = true
                UIManager:setDirty(self, "full")
            end)
    else
        row("　現在の空域の地図を更新", "実行", function()
            self:_confirm_map_update("current")
        end)
        row("　全空域の地図を更新", "実行", function()
            self:_confirm_map_update("all")
        end)
    end
    row("　空港・滑走路オーバーレイ",
        st:get("show_airports") and "ON" or "OFF", function()
            st:set("show_airports", not st:get("show_airports"))
            UIManager:setDirty(self, "full")
        end)
    row("　　空港データ（タップで再読込）",
        self:_airports_status_text(), function()
            self:_load_airports()
            self:_set_notice("空港データ: "
                .. self:_airports_status_text())
            UIManager:setDirty(self, "full")
        end)
    -- 個別のキャッシュ容量と削除は詳細画面へ分ける。
    -- 設定トップには合計だけを置く（2026-12-19実機確認）。
    local stats = self:_cache_stats()
    row("　キャッシュ合計",
        fmt_bytes(stats.tiles.bytes + stats.backgrounds.bytes),
        function()
            self.screen_id = "cache"
            self.cache_page = 1
            UIManager:setDirty(self, "full")
        end)
    -- 「情報」の章は3ページ目でキャッシュ合計の直後へ続ける。
    section("情報")
    row("　アップデートを確認", "v" .. VERSION, function()
        self:_check_update()
    end)
    row("　出典・利用条件", "開く", function()
        self.screen_id = "info"
        self.info_page = 1
        UIManager:setDirty(self, "full")
    end)
    return rows
end

-- 設定系の行描画（設定画面とキャッシュ詳細で共通）。
-- 配色は従来どおりとし、見出し・ラベル・値の垂直位置と
-- 右端値の整列だけを揃える。ラベルは値と重ならない幅へ
-- 字を小さくして全文を描き、省略記号は使わない。
-- row_hは一律の高さ、または行ごとの高さの表
-- （長い右寄せ値の行だけ垂直余白を増やす場合）。
function Frame:_paint_setting_rows(bb, L, rows, y, row_h,
        text_size, section_size)
    local scale = L.scale
    local left_x = L.margin + math.floor(16 * scale)
    local right_edge = L.w - L.margin
        - math.floor(16 * scale)
    for index, row in ipairs(rows) do
        local rh = type(row_h) == "table" and row_h[index]
            or row_h
        local gap = math.floor((rh >= math.floor(54 * scale)
            and 8 or 6) * scale)
        local content_h = rh - gap
        local function centered_y(size, bold)
            local h = text_dimen("あ", size, bold).h
            return y + math.max(0,
                math.floor((content_h - h) / 2))
        end
        -- 箱で囲わず下線のみ。文字は下線より十分上に置く。
        local underline_y = y + rh - gap
        if row.section then
            draw_text(bb, row.section, L.margin,
                centered_y(section_size, true),
                section_size, true, DARK_GRAY)
            bb:paintRect(L.margin, underline_y,
                L.w - 2 * L.margin, 2, GRAY)
        else
            local rect = {
                x = L.margin, y = y,
                w = L.w - 2 * L.margin, h = rh,
            }
            if row.action then
                self:_add_button(rect, row.action)
            end
            local value = row.value or ""
            local value_size = fit_font_size(value,
                math.floor((L.w - 2 * L.margin) * 0.52),
                text_size, true)
            local vd = text_dimen(value, value_size, true)
            local value_x = right_edge - vd.w
            if row.kind == "brightness" then
                local fl = frontlight_state()
                local label_color = fl and BLACK or DARK_GRAY
                draw_cell(bb, row.label, left_x,
                    centered_y(text_size, false),
                    math.floor(150 * scale),
                    text_size, false, label_color)
                -- 左端が暗く右端が明るいスライダー状のバー。
                -- 左側タップで暗く、右側タップで明るくする。
                -- 「-」「+」とバーの左右余白を広げ、ラベルや
                -- 現在値と近づきすぎないようにする（誤タップ防止）。
                local bar_left = L.margin
                    + math.floor(272 * scale)
                local bar_right = value_x
                    - math.floor(84 * scale)
                local bar_w = math.max(
                    math.floor(80 * scale), bar_right - bar_left)
                local bar_h = math.max(10,
                    math.floor(14 * scale))
                local bar_y = y + math.floor(
                    (content_h - bar_h) / 2)
                local sign_size = text_size
                local sign_y = centered_y(sign_size, true)
                draw_text_centered(bb, "-",
                    bar_left - math.floor(40 * scale),
                    sign_y, sign_size, true, label_color)
                draw_text_centered(bb, "+",
                    bar_left + bar_w + math.floor(40 * scale),
                    sign_y, sign_size, true, label_color)
                local border = fl and GRAY or LIGHT_GRAY
                bb:paintRect(bar_left, bar_y, bar_w, 2, border)
                bb:paintRect(bar_left, bar_y + bar_h - 2,
                    bar_w, 2, border)
                bb:paintRect(bar_left, bar_y, 2, bar_h, border)
                bb:paintRect(bar_left + bar_w - 2, bar_y,
                    2, bar_h, border)
                if fl then
                    local fill_w = math.floor(
                        (bar_w - 4) * fl.percent / 100)
                    if fill_w > 0 then
                        bb:paintRect(bar_left + 2, bar_y + 2,
                            fill_w, bar_h - 4, BLACK)
                    end
                end
                draw_text(bb, value, value_x,
                    centered_y(value_size, true),
                    value_size, true, label_color)
            else
                local label_max = value_x - left_x
                    - math.floor(16 * scale)
                draw_cell(bb, row.label, left_x,
                    centered_y(text_size, false),
                    math.max(math.floor(80 * scale), label_max),
                    text_size, false, BLACK)
                draw_text(bb, value, value_x,
                    centered_y(value_size, true),
                    value_size, true, BLACK)
            end
            bb:paintRect(L.margin, underline_y,
                L.w - 2 * L.margin, 1, LIGHT_GRAY)
        end
        y = y + rh
    end
    return y
end

function Frame:_paint_settings(bb, L)
    local y0 = self:_header(bb, L, "設定")
    y0 = self:_paint_notice(bb, L, y0)
    local scale = L.scale
    local rows = self:_settings_rows()
    -- ページ分割：3ページ構成（1/3空域・表示、2/3取得・電源、
    -- 3/3地図・キャッシュ・情報）。章の改ページ指定で分ける。
    -- フォントサイズは全ページで1ページ目基準に統一し、
    -- 項目過多による文字の縮小はしない。
    -- ページ送りの上端から余白を空けた範囲へ収める。
    -- ページ送りの高さは設定系で56px相当に統一する。
    local pager_h = math.floor(56 * scale)
    local pager_y = L.content_h - pager_h
        - math.floor(16 * scale)
    local avail_h = pager_y - math.floor(12 * scale) - y0
    local base_row_h = math.floor(60 * scale)
    -- 小さい画面向けの退避用。章のまとまりがこの行高でも
    -- 収まらない場合だけ分割する（PW3横置きでは分割しない）。
    local min_row_h = math.floor(48 * scale)
    local text_size = math.floor(19 * scale)
    local section_size = math.floor(18 * scale)
    -- まず改ページ指定だけで章のまとまりへ分ける。
    local segments = { {} }
    for _, row in ipairs(rows) do
        local cur = segments[#segments]
        if row.page_break_before and #cur > 0 then
            segments[#segments + 1] = {}
            cur = segments[#segments]
        end
        cur[#cur + 1] = row
    end
    -- まとまりが最小行高でも収まらない場合だけ分割する
    -- （小さい画面向けの退避。通常のPW3横置きでは分割しない）。
    local pages_list = {}
    for _, segment in ipairs(segments) do
        local per_page = math.max(1,
            math.floor(avail_h / min_row_h))
        if #segment <= per_page then
            pages_list[#pages_list + 1] = segment
        else
            local page = {}
            for _, row in ipairs(segment) do
                if #page >= per_page then
                    pages_list[#pages_list + 1] = page
                    page = {}
                end
                page[#page + 1] = row
            end
            if #page > 0 then
                pages_list[#pages_list + 1] = page
            end
        end
    end
    local pages = #pages_list
    self.settings_page = self.settings_page or 1
    if self.settings_page > pages then
        self.settings_page = pages
    end
    local page_rows = pages_list[self.settings_page]
    -- 行高は通常60px相当とし、「自動（充電で切替）」や
    -- 「279件（2026-12-19生成）」など長い右寄せ値の行だけ
    -- 垂直余白を少し増やす。通知表示などで全体が収まらない
    -- 場合は行高だけを均等に詰め、文字は小さくしない。
    local row_heights = {}
    local total_h = 0
    for i, row in ipairs(page_rows) do
        local h = base_row_h
        if not row.section and row.value
                and text_dimen(row.value, text_size, true).w
                    > math.floor(180 * scale) then
            h = h + math.floor(10 * scale)
        end
        row_heights[i] = h
        total_h = total_h + h
    end
    if total_h > avail_h and #page_rows > 0 then
        local shrink = math.ceil(
            (total_h - avail_h) / #page_rows)
        for i = 1, #row_heights do
            row_heights[i] = math.max(min_row_h,
                row_heights[i] - shrink)
        end
    end
    self:_paint_setting_rows(bb, L, page_rows, y0, row_heights,
        text_size, section_size)
    if pages > 1 then
        self:_paint_pager(bb, L, self.settings_page, pages,
            function(page)
                self.settings_page = page
                UIManager:setDirty(self, "full")
            end, pager_y, pager_h)
    end
end

-- キャッシュ詳細画面の行。個別容量の確認と、確認付き削除を
-- ここに集める（2026-12-19実機確認）。
function Frame:_cache_rows()
    local rows = {}
    local function section(text)
        rows[#rows + 1] = { section = text }
    end
    local function row(label, value, action)
        rows[#rows + 1] = {
            label = label, value = value, action = action,
        }
    end
    local stats = self:_cache_stats()
    section("共有タイル")
    row("　共有タイルキャッシュ",
        string.format("%d枚・%s（上限%s）",
            stats.tiles.count, fmt_bytes(stats.tiles.bytes),
            fmt_bytes(self.tile_cap_bytes)), nil)
    row("　共有タイルキャッシュを削除", "実行", function()
        self:_confirm_delete_tiles()
    end)
    row("　キャッシュ破損検証", "実行", function()
        self:_verify_tile_cache()
    end)
    section("背景")
    row("　背景キャッシュ合計",
        string.format("%d件・%s", stats.backgrounds.count,
            fmt_bytes(stats.backgrounds.bytes)), nil)
    row("　背景キャッシュを削除", "実行", function()
        self:_confirm_delete_all_backgrounds()
    end)
    -- 空域ごとの背景キャッシュ（有無・容量・最終使用）。
    -- タップでその空域分だけ削除する（確認付き）。
    for _, profile in ipairs(Profiles.all(self.profile_state)) do
        local per = stats.per_profile[profile.id]
        if per and per.count > 0 then
            local prof = profile
            row("　　背景: " .. prof.name,
                string.format("%d件・%s・%s", per.count,
                    fmt_bytes(per.bytes),
                    per.used > 0
                        and os.date("%m/%d", per.used) or "-"),
                function()
                    self:_confirm_delete_profile_backgrounds(prof)
                end)
        else
            row("　　背景: " .. profile.name, "なし", nil)
        end
    end
    section("合計")
    row("　キャッシュ合計",
        fmt_bytes(stats.tiles.bytes + stats.backgrounds.bytes),
        nil)
    return rows
end

function Frame:_paint_cache(bb, L)
    local y0 = self:_header(bb, L, "キャッシュ詳細")
    y0 = self:_paint_notice(bb, L, y0)
    local scale = L.scale
    local row_h = math.floor(60 * scale)
    local rows = self:_cache_rows()
    -- 「設定へ戻る」とページ送りが重ならないよう、ページ送りは
    -- 戻るボタンの行より上に置き、行はその上までに収める。
    local back_y = L.content_h - math.floor(96 * scale)
    local pager_h = math.floor(56 * scale)
    local pager_y = back_y - pager_h - math.floor(16 * scale)
    local per_page = math.max(1, math.floor(
        (pager_y - math.floor(12 * scale) - y0) / row_h))
    local pages = math.max(1, math.ceil(#rows / per_page))
    self.cache_page = self.cache_page or 1
    if self.cache_page > pages then
        self.cache_page = pages
    end
    local page_rows = {}
    local first = (self.cache_page - 1) * per_page + 1
    for i = first, math.min(#rows, first + per_page - 1) do
        page_rows[#page_rows + 1] = rows[i]
    end
    self:_paint_setting_rows(bb, L, page_rows, y0, row_h,
        math.floor(19 * scale), math.floor(18 * scale))
    if pages > 1 then
        self:_paint_pager(bb, L, self.cache_page, pages,
            function(page)
                self.cache_page = page
                UIManager:setDirty(self, "full")
            end, pager_y, pager_h)
    end
    local back_rect = {
        x = L.margin, y = back_y,
        w = math.floor(260 * scale), h = math.floor(68 * scale),
    }
    self:_draw_button(bb, L, back_rect, "設定へ戻る", false,
        function()
            self.screen_id = "settings"
            UIManager:setDirty(self, "full")
        end)
end

-- 端末情報（星空フォトフレームの設定画面を参考にした構成）。
-- 取得できない値は推測で埋めず「不明」と示す。シェル実行を
-- 伴うため短時間保持する。
function Frame:_device_info()
    local now = os.time()
    if self._device_info_cache
            and now - (self._device_info_at or 0) < 10 then
        return self._device_info_cache
    end
    local lines = {}
    local function add(label, value)
        if value ~= nil and value ~= "" then
            value = tostring(value)
        else
            value = "不明"
        end
        lines[#lines + 1] = { label = label, value = value }
    end
    add("adsbradar", "v" .. VERSION)
    local ok_ver, koreader_ver = pcall(require, "version")
    local koreader_str = nil
    if ok_ver and type(koreader_ver) == "table"
            and koreader_ver.getShortVersion then
        local ok2, v = pcall(function()
            return koreader_ver:getShortVersion()
        end)
        if ok2 then koreader_str = tostring(v) end
    elseif ok_ver and type(koreader_ver) == "string" then
        koreader_str = koreader_ver
    end
    add("KOReader", koreader_str)
    add("端末", Device.model)
    local firmware = Device.firmware_rev
        or shell_output("cat /etc/prettyversion.txt")
    if firmware then
        firmware = tostring(firmware)
            :gsub("%s*%(.*%)%s*$", "")
    end
    add("ファームウェア", firmware)
    -- インターフェースごとのIPv4アドレス。
    local ip_out = shell_output("ip -4 addr show")
        or shell_output("ifconfig")
    local found_ip = false
    if ip_out then
        local iface = nil
        for line in ip_out:gmatch("[^\n]+") do
            local name = line:match("^%d+:%s+([%w_%-%.]+)[:@]")
                or line:match("^([%w_%-%.]+)%s+Link")
            if name then iface = name end
            local addr = line:match(
                    "inet%s+(%d+%.%d+%.%d+%.%d+)")
                or line:match(
                    "inet addr:(%d+%.%d+%.%d+%.%d+)")
            if addr and addr ~= "127.0.0.1" then
                add("IP (" .. (iface or "?") .. ")", addr)
                found_ip = true
            end
        end
    end
    if not found_ip then
        add("IPアドレス", nil)
    end
    local ssid = shell_output("iwgetid -r")
        or shell_output("lipc-get-prop com.lab126.wifid ssid")
    if ssid and #ssid <= 40 then
        add("Wi-Fi", ssid)
    end
    local capacity, charging = battery_info()
    add("電池", capacity and string.format("%d%%%s", capacity,
        charging and " 充電中" or "") or nil)
    local screen_w, screen_h = self:_screen_size()
    add("画面", string.format("%dx%d・%dppi",
        screen_w, screen_h, self:_dpi(screen_w, screen_h)))
    add("軽量モード", DeviceLogic.state_label(
        self:_light_setting(), self:_light_mode()))
    local df = shell_output(
        "df -k '" .. DataStorage:getFullDataDir() .. "'")
    local avail_kb = df
        and tonumber(df:match("%s(%d+)%s+%d+%%%s"))
    add("空き容量", avail_kb
        and string.format("%.1f GB", avail_kb / 1048576)
        or nil)
    local uptime = shell_output("cat /proc/uptime")
    local up_sec = uptime
        and tonumber(uptime:match("^(%d+)"))
    if up_sec then
        local d = math.floor(up_sec / 86400)
        local h = math.floor(up_sec % 86400 / 3600)
        local m = math.floor(up_sec % 3600 / 60)
        add("稼働時間", d > 0
            and string.format("%d日%d時間", d, h)
            or string.format("%d時間%d分", h, m))
    end
    self._device_info_cache = lines
    self._device_info_at = now
    return lines
end

function Frame:_paint_info(bb, L)
    local y = self:_header(bb, L, "出典・利用条件")
    local scale = L.scale
    -- 左側：出典と利用条件。右側：端末情報
    -- （星空フォトフレームの設定画面を参考にした構成）。
    -- 配色は従来どおりとし、折り返し・行間・余白だけを直す。
    local info_w = math.floor(500 * scale)
    local info_x = L.w - L.margin - info_w
    local left_w = info_x - L.margin - math.floor(56 * scale)
    local airport_line = "空港データ: OurAirports（PD）"
    if self.airports_state == "ready" and self.airports then
        airport_line = airport_line .. " "
            .. self:_airports_status_text()
    elseif self.airports_state == "corrupt" then
        airport_line = airport_line .. " 破損のため未表示"
    else
        airport_line = airport_line .. " 未配置のため未表示"
    end
    local license_lines = {
        "ADS-B Radar v" .. VERSION
            .. "（adsbradar.koplugin）",
        "ライセンス: MIT License",
        "Copyright (c) 2026 Tatsuki Yonezawa",
        "地図: 国土地理院 最適化ベクトルタイルを加工して表示",
        "航空機: adsb.fi Open Data（個人・非商用利用のみ）",
        "　出典表示と取得間隔の制限を守ること。"
            .. "商用利用や施設での公開展示には使わないこと。",
        "推定経路: adsbdb.com",
        "　コールサインからの推定。実際の飛行と異なる場合が"
            .. "ある。便詳細と、空港タブ近傍推定の表示中ページの"
            .. "行について照会し、路線データは保存・再配布しない。",
        airport_line,
        -- 空港JSONの期待配置先をフルパスで示し、配置場所と
        -- ファイル名を照合できるようにする。パスはスラッシュ
        -- 単位で折り返し、右ペインへ侵入させない。
        "　期待配置先: " .. self:_airports_path(),
    }
    if self.airports_state ~= "ready" then
        local names = list_dir(data_dir())
        table.sort(names)
        license_lines[#license_lines + 1] = "　フォルダ内: "
            .. (#names > 0 and table.concat(names, ", ")
                or "（空）")
            .. "／診断: airports_diag.txt"
    end
    -- 本文は3ブロックに整理し、左ペイン内でページ送りする。
    -- 出典・利用条件の文面は落とさない。
    local blocks = {
        { title = "出典・ライセンス", lines = license_lines },
        { title = "API・データ注記", lines = {
            "空港発着: AirLabs（利用者自身のキーで照会）。",
            "　キー未設定時とAPI利用OFF時はadsb.fi近傍推定で、"
                .. "時刻表・遅延は分からない。",
            "　AirLabsキー: "
                .. (self:_airlabs_key() and "設定済み" or "未設定")
                .. "／API利用: "
                .. (self:_airport_api_enabled()
                    and "ON" or "OFF"),
            "表示は遅延・欠測を含む。航空管制・航法・安全判断には"
                .. "使わないこと。",
        } },
        { title = "配置パス", lines = {
            "データ配置: koreader/settings/adsbradar/",
            "　profiles.json / settings.lua",
            "　airports_jp.json / airlabs_key.txt",
            "　tiles/ / backgrounds/",
            "地図は設定画面から更新するまで表示されない。",
        } },
    }
    local size = math.floor(17 * scale)
    local font_h = text_dimen("あ", size, false).h
    -- 行間は文字実寸の1.5倍以上とし、行同士を重ねない。
    local line_h = math.max(math.floor(30 * scale),
        math.ceil(font_h * 1.5))
    -- 下部は「設定へ戻る」と左ペインのページ送りの行、その上に
    -- データ取得状態の行を固定し、本文とは領域を分ける。
    local back_h = math.floor(68 * scale)
    local back_y = L.content_h - math.floor(96 * scale)
    local status_lines = wrap_info_text(
        "データ取得状態: " .. self:_fetch_status_text(),
        size, false, left_w)
    local status_y = back_y - math.floor(16 * scale)
        - #status_lines * line_h
    local body_bottom = status_y - math.floor(16 * scale)
    local per_page = math.max(1,
        math.floor((body_bottom - y) / line_h))

    local display = {}
    for bi, block in ipairs(blocks) do
        if bi > 1 then
            display[#display + 1] = { text = "", blank = true }
        end
        display[#display + 1] = {
            text = block.title, bold = true, heading = true,
        }
        for _, line in ipairs(block.lines) do
            for _, wrapped in ipairs(wrap_info_text(
                    line, size, false, left_w)) do
                display[#display + 1] = { text = wrapped }
            end
        end
    end
    -- ページ分割。見出しだけがページ末尾に残らないようにする。
    local pages_list = {}
    local page = {}
    local i = 1
    while i <= #display do
        local line = display[i]
        if line.blank and #page == 0 then
            i = i + 1
        elseif #page >= per_page then
            pages_list[#pages_list + 1] = page
            page = {}
        elseif line.heading and #page > 0
                and #page + 2 > per_page then
            pages_list[#pages_list + 1] = page
            page = {}
        else
            page[#page + 1] = line
            i = i + 1
        end
    end
    if #page > 0 or #pages_list == 0 then
        pages_list[#pages_list + 1] = page
    end
    local pages = #pages_list
    self.info_page = self.info_page or 1
    if self.info_page > pages then self.info_page = pages end
    if self.info_page < 1 then self.info_page = 1 end
    local ly = y
    for _, line in ipairs(pages_list[self.info_page]) do
        if line.text ~= "" then
            -- 折り返し済みのため切り詰めずそのまま描く。
            draw_text(bb, line.text, L.margin, ly,
                size, line.bold, BLACK)
        end
        ly = ly + line_h
    end
    local sy = status_y
    for _, line in ipairs(status_lines) do
        draw_text(bb, line, L.margin, sy, size, false, BLACK)
        sy = sy + line_h
    end

    -- 右側の端末情報パネル。縦線で区切り、項目名を左、
    -- 値を右に寄せる。内容は従来どおりとし、項目数が多い
    -- 場合だけ行間と字を詰めて戻るボタンの行と重ねない。
    bb:paintRect(info_x - math.floor(28 * scale), y,
        2, back_y - math.floor(16 * scale) - y, GRAY)
    local iy = y
    draw_text_centered(bb, "端末情報",
        info_x + math.floor(info_w / 2), iy,
        math.floor(20 * scale), true, BLACK)
    iy = iy + math.floor(52 * scale)
    local device_lines = self:_device_info()
    local info_size = math.floor(15 * scale)
    local avail_h = back_y - math.floor(16 * scale) - iy
    local info_floor = min_font_size()
    while info_size > info_floor and #device_lines > 0
            and math.floor(avail_h / #device_lines)
                < text_dimen("あ", info_size, false).h
                    + math.floor(10 * scale) do
        info_size = math.max(info_floor,
            info_size - 1 / font_factor)
    end
    -- 下限まで縮めても収まらない場合は、字をさらに小さく
    -- せず、左ペインのページ送りに合わせて端末情報を分ける。
    local shown_lines = device_lines
    local min_row_h = text_dimen("あ", info_size, false).h
        + math.floor(10 * scale)
    if #device_lines > 0
            and avail_h / #device_lines < min_row_h then
        local per_page_info = math.max(1,
            math.floor(avail_h / min_row_h))
        local info_pages = math.ceil(
            #device_lines / per_page_info)
        local first = ((self.info_page - 1) % info_pages)
            * per_page_info + 1
        shown_lines = {}
        for i = first, math.min(#device_lines,
                first + per_page_info - 1) do
            shown_lines[#shown_lines + 1] = device_lines[i]
        end
    end
    local info_row_h = #shown_lines > 0
        and math.min(math.floor(48 * scale),
            math.floor(avail_h / #shown_lines))
        or math.floor(48 * scale)
    for _, line in ipairs(shown_lines) do
        local label_w = math.floor(info_w * 0.38)
        local value_w = info_w - label_w
        local label_size = fit_font_size(
            line.label, label_w, info_size, false)
        draw_text(bb, line.label, info_x, iy,
            label_size, false, DARK_GRAY)
        local value_size = fit_font_size(
            line.value, value_w, info_size, false)
        local vd = text_dimen(line.value, value_size, false)
        draw_text(bb, line.value, info_x + info_w - vd.w, iy,
            value_size, false, BLACK)
        iy = iy + info_row_h
    end

    local back_rect = {
        x = L.margin, y = back_y,
        w = math.floor(260 * scale), h = back_h,
    }
    self:_draw_button(bb, L, back_rect, "設定へ戻る", false,
        function()
            self.screen_id = "settings"
            UIManager:setDirty(self, "full")
        end)
    if pages > 1 then
        -- 左ペインのページ送りは戻るボタンと同じ行・同じ高さ。
        local pager_w = math.floor(140 * scale)
        local prev_rect = {
            x = L.margin + math.floor(284 * scale), y = back_y,
            w = pager_w, h = back_h,
        }
        local next_rect = {
            x = L.margin + left_w - pager_w, y = back_y,
            w = pager_w, h = back_h,
        }
        if self.info_page > 1 then
            self:_draw_button(bb, L, prev_rect, "前へ", false,
                function()
                    self.info_page = self.info_page - 1
                    UIManager:setDirty(self, "full")
                end)
        end
        local page_text = self.info_page .. " / " .. pages
        local page_size = math.floor(22 * scale)
        local page_dimen = text_dimen(page_text, page_size, false)
        draw_text_centered(bb, page_text,
            (prev_rect.x + prev_rect.w + next_rect.x) / 2,
            back_y + math.floor((back_h - page_dimen.h) / 2),
            page_size, false, DARK_GRAY)
        if self.info_page < pages then
            self:_draw_button(bb, L, next_rect, "次へ", false,
                function()
                    self.info_page = self.info_page + 1
                    UIManager:setDirty(self, "full")
                end)
        end
    end
end

--------------------------------------------------------------------------
-- タッチ／閉じる
--------------------------------------------------------------------------

function Frame:onTap(ges)
    local x, y = ges.pos.x, ges.pos.y
    for i = #self.buttons, 1, -1 do
        local button = self.buttons[i]
        if in_rect(x, y, button.rect) then
            -- 明るさ行のように左右で動作が変わる行のため、
            -- タップ座標と行矩形も渡す（不要な行は無視する）。
            button.action(x, y, button.rect)
            return true
        end
    end
    if self.screen_id == "radar" and self.radar_items then
        -- 余裕のある半径内で最も近い航空機を選択する。
        local L = self:_layout()
        local best, best_dist = nil, math.floor(70 * L.scale)
        for _, item in ipairs(self.radar_items) do
            local d = math.sqrt((item.x - x) ^ 2 + (item.y - y) ^ 2)
            if d < best_dist then
                best, best_dist = item, d
            end
        end
        if best then
            if best.ac.hex == self.selected_hex
                    and self.detail_ac
                    and self.detail_ac.hex == best.ac.hex then
                -- 選択中の機体への2回目のタップで便詳細へ。
                self.detail_ac = best.ac
                self.detail_seen_at = self.fetched_at or os.time()
                self:_open_flight()
            else
                -- 1回目のタップは選択のみ。概要をパネルに出す。
                self:_cancel_route_query(false)
                self.selected_hex = best.ac.hex
                self.detail_ac = best.ac
                self.detail_seen_at = self.fetched_at or os.time()
                UIManager:setDirty(self, "ui")
            end
            return true
        end
        -- 空所タップは選択解除。
        if self.selected_hex then
            self:_cancel_route_query(false)
            self.selected_hex = nil
            self.detail_ac = nil
            self.detail_seen_at = nil
            UIManager:setDirty(self, "ui")
        end
    end
    return true
end

function Frame:close()
    if self.closed then return end
    self.closed = true
    self:_cancel_route_query(false)
    self:_cancel_airport_auto()
    self.airport_gen = self.airport_gen + 1
    if self.map_update then
        self.map_update.cancelled = true
    end
    self:_cancel_timers()
    self:_stop_keep_awake()
    self:_free_bg()
    UIManager:close(self)
    if self.on_close then
        self.on_close()
    end
end

function Frame:onCloseWidget()
    -- close()を経ずにKOReaderが閉じた場合の後始末。
    self.closed = true
    self:_cancel_route_query(false)
    self:_cancel_airport_auto()
    self.airport_gen = self.airport_gen + 1
    if self.map_update then
        self.map_update.cancelled = true
    end
    self:_cancel_timers()
    self:_stop_keep_awake()
    self:_free_bg()
end

--------------------------------------------------------------------------
-- プラグイン
--------------------------------------------------------------------------

local AdsBRadar = WidgetContainer:extend{
    name = "adsbradar",
    is_doc_only = false,
}

function AdsBRadar:init()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function AdsBRadar:open_frame()
    if self.frame and not self.frame.closed then
        return
    end
    self._orig_rotation = Screen:getRotationMode()
    local mode = Screen.DEVICE_ROTATED_CLOCKWISE
    if Screen:getRotationMode() ~= mode then
        Screen:setRotationMode(mode)
    end
    local frame = Frame:new{
        plugin = self,
        on_close = function()
            if self._orig_rotation ~= nil
                    and Screen:getRotationMode()
                        ~= self._orig_rotation then
                Screen:setRotationMode(self._orig_rotation)
            end
            self._orig_rotation = nil
            self.frame = nil
            UIManager:setDirty("all", "full")
        end,
    }
    -- 既定プロファイルで開く（仕様書3.1）。
    if frame.profile_state.default_id
            ~= frame.profile_state.current_id then
        frame:_select_profile(frame.profile_state.default_id, true)
    end
    self.frame = frame
    UIManager:show(frame, "full")
end

function AdsBRadar:addToMainMenu(menu_items)
    menu_items.adsbradar = {
        text = _("ADS-B Radar"),
        sorting_hint = "more_tools",
        callback = function() self:open_frame() end,
    }
end

return AdsBRadar
