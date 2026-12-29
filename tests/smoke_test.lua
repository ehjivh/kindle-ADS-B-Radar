-- スモークテスト：スタブ化したKOReaderモジュールに対してmain.luaを読み込み、
-- フレームの各画面、取得、地図更新を通して動かす。
-- tests/run_smoke.py経由で実行する。実機テストの代替ではない。

package.path = "adsbradar.koplugin/?.lua;" .. package.path

local scheduled = {}
local scheduled_delays = {}
local shown = {}
local drawn_texts = {} -- {text=, size=} の記録（切り詰め検証用）

local function make_bb()
    local bb = { rects = 0, rect_list = {} }
    function bb:paintRect(x, y, w, h, color)
        self.rects = self.rects + 1
        self.rect_list[#self.rect_list + 1] = {
            x = x, y = y, w = w, h = h, color = color,
        }
    end
    function bb:free() end
    return bb
end

local Blitbuffer = {
    COLOR_BLACK = 0, COLOR_WHITE = 15, COLOR_GRAY = 8,
    COLOR_LIGHT_GRAY = 12, COLOR_DARK_GRAY = 4,
    TYPE_BB8 = 8,
    -- ラベル色（#333／#CCC）の直接指定を値そのままで記録する。
    Color8 = function(v) return v end,
    new = function(w, h, t) return make_bb() end,
}
package.preload["ffi/blitbuffer"] = function() return Blitbuffer end

-- 画面寸法・DPI・モデル名は差し替え可能とし、後半で
-- 無印Kindle第7世代（800x600・167ppi）を再現する。
local screen_w, screen_h, screen_dpi = 1448, 1072, 300
local device_model = "Kindle Paperwhite"
local Screen = {
    DEVICE_ROTATED_CLOCKWISE = 1,
    DEVICE_ROTATED_COUNTER_CLOCKWISE = 2,
    _rot = 0,
}
function Screen:getWidth() return screen_w end
function Screen:getHeight() return screen_h end
function Screen:getDPI() return screen_dpi end
function Screen:getRotationMode() return self._rot end
function Screen:setRotationMode(m) self._rot = m end

local Device = { screen = Screen }
setmetatable(Device, { __index = function(_, k)
    if k == "model" then return device_model end
    return nil
end })
function Device:isKindle() return false end
function Device:getPowerDevice()
    return {
        getCapacity = function() return 80 end,
        isCharging = function() return true end,
    }
end
package.preload["device"] = function() return Device end

package.preload["datastorage"] = function()
    return {
        getFullDataDir = function() return "/tmp/adsb_smoke" end,
        getSettingsDir = function()
            return "/tmp/adsb_smoke/settings" end,
    }
end

package.preload["ui/font"] = function()
    return { getFace = function(self, name, size)
        return { size = size, name = name } end }
end

package.preload["ui/geometry"] = function()
    local Geom = {}
    function Geom:new(o) return o end
    return Geom
end

local function widget_class()
    local cls = {}
    function cls:extend(o)
        o = o or {}
        setmetatable(o, { __index = self })
        o.__index = o
        return o
    end
    function cls:new(o)
        o = o or {}
        setmetatable(o, { __index = self })
        if o.init then o:init() end
        return o
    end
    function cls:registerTouchZones(zones)
        self._zones = zones
    end
    return cls
end

package.preload["ui/widget/container/inputcontainer"] = function()
    return widget_class()
end
package.preload["ui/widget/container/widgetcontainer"] = function()
    return widget_class()
end

local function dialog_class()
    local cls = {}
    function cls:new(o)
        o = o or {}
        setmetatable(o, { __index = self })
        function o:getInputText() return o.input or "" end
        function o:onShowKeyboard() end
        return o
    end
    return cls
end
package.preload["ui/widget/confirmbox"] = dialog_class
package.preload["ui/widget/infomessage"] = dialog_class
package.preload["ui/widget/inputdialog"] = dialog_class

package.preload["ui/widget/textwidget"] = function()
    local TW = {}
    function TW:new(o)
        o = o or {}
        setmetatable(o, { __index = self })
        return o
    end
    function TW:getSize()
        -- 概算：1バイトあたり0.4×サイズ（日本語を過大評価する）。
        -- ポイント指定はDPIで換算されるため、ピクセル寸法には
        -- DPI/300を掛ける（PW3・300ppiでは従来と同一。
        -- 167ppiでは同じポイント数でもピクセルは約0.56倍）。
        local px = screen_dpi / 300
        return {
            w = math.floor(#self.text * self.face.size * 0.4 * px),
            h = math.max(1,
                math.floor(self.face.size * px + 0.5)),
        }
    end
    function TW:paintTo(bb, x, y)
        drawn_texts[#drawn_texts + 1] = {
            text = self.text, size = self.face.size, x = x, y = y,
            fgcolor = self.fgcolor,
            bold = self.face.name == "tfont",
        }
    end
    function TW:free() end
    return TW
end

local UIManager = {}
function UIManager:show(w) shown[#shown + 1] = w end
function UIManager:close(w) end
function UIManager:setDirty(w, mode) end
function UIManager:scheduleIn(delay, fn)
    scheduled[#scheduled + 1] = fn
    scheduled_delays[#scheduled_delays + 1] = delay
end
function UIManager:unschedule(fn)
    for i, f in ipairs(scheduled) do
        if f == fn then table.remove(scheduled, i) end
    end
end
package.preload["ui/uimanager"] = function() return UIManager end

local settings_store = {}
package.preload["luasettings"] = function()
    return {
        open = function(self, path)
            return {
                readSetting = function(_, k)
                    return settings_store[k] end,
                saveSetting = function(_, k, v)
                    settings_store[k] = v end,
                flush = function() end,
            }
        end,
    }
end

package.preload["pluginshare"] = function() return {} end
-- lfsモック：ホストのlupaはio.popen不可のため、lsの結果を
-- 一時ファイル経由で読むイテレータとして実装する。
package.preload["libs/libkoreader-lfs"] = function()
    return {
        dir = function(path)
            local tmp = "/tmp/adsb_smoke_ls.txt"
            os.execute("ls -1 '" .. path:gsub("'", "'\\''")
                .. "' > " .. tmp .. " 2>/dev/null")
            local names = {}
            local f = io.open(tmp, "rb")
            if f then
                for line in f:lines() do
                    names[#names + 1] = line
                end
                f:close()
            end
            local i = 0
            return function()
                i = i + 1
                return names[i]
            end
        end,
    }
end
package.preload["logger"] = function()
    return {
        warn = function(...) print("WARN", ...) end,
        err = function(...) print("ERR", ...) end,
        info = function() end,
    }
end
package.preload["gettext"] = function()
    return function(s) return s end
end

-- プラグイン自前のコーデックによるjson
local Profiles = require("adsbradar_profiles")
package.preload["json"] = function()
    return { decode = function(text)
        local v, err = Profiles.json_decode(text)
        if v == nil then error(err) end
        return v
    end }
end

-- ネットワークスタブ：adsb.fiのJSONと国土地理院タイルのバイト列。
local fixture = io.open("phase0/tiles/10_897_407.pbf", "rb")
local tile_bytes = fixture and fixture:read("*a") or nil
if fixture then fixture:close() end

package.preload["ltn12"] = function()
    return { sink = { table = function(chunks)
        return function(chunk)
            if chunk then chunks[#chunks + 1] = chunk end
            return 1
        end
    end } }
end
package.preload["socket"] = function() return {} end
package.preload["ssl.https"] = function()
    return {
        request = function(req)
            local body
            if req.url:find("api.github.com", 1, true) then
                _G.github_requests = (_G.github_requests or 0) + 1
                local mode = _G.github_release_mode or "none"
                if mode == "none" then
                    return 1, 404, {}
                end
                local tag = mode == "newer"
                    and "v9.9.9" or "v0.0.1"
                body = '{"tag_name":"' .. tag .. '",'
                    .. '"name":"test release",'
                    .. '"body":"## 変更\\n- 空港表示",'
                    .. '"assets":[{"name":"adsbradar-'
                    .. tag .. '.zip",'
                    .. '"browser_download_url":"https://github.com/'
                    .. 'ehjivh/kindle-ADS-B-Radar/releases/download/'
                    .. tag .. '/adsbradar-' .. tag .. '.zip",'
                    .. '"size":' .. tostring(
                        _G.update_zip_size or 0) .. '}]}'
            elseif req.url:find("adsbradar-v9.9.9.zip", 1, true) then
                _G.update_zip_downloads =
                    (_G.update_zip_downloads or 0) + 1
                body = _G.update_zip_bytes
                if not body then return nil, "no zip fixture" end
            elseif req.url:find("airlabs.co", 1, true) then
                _G.airlabs_requests =
                    (_G.airlabs_requests or 0) + 1
                if req.url:find("dep_iata=", 1, true) then
                    body = '{"response":[{'
                        .. '"airline_iata":"NH",'
                        .. '"flight_iata":"NH123",'
                        .. '"flight_icao":"ANA123",'
                        .. '"dep_iata":"KIX","dep_terminal":"1",'
                        .. '"dep_gate":"12",'
                        .. '"dep_time":"2026-12-19 19:00",'
                        .. '"dep_estimated":"2026-12-19 19:25",'
                        .. '"dep_delayed":25,'
                        .. '"arr_iata":"HND",'
                        .. '"arr_time":"2026-12-19 20:10",'
                        .. '"status":"scheduled"}]}'
                else
                    body = '{"response":[{'
                        .. '"airline_iata":"JL",'
                        .. '"flight_iata":"JL456",'
                        .. '"dep_iata":"HND",'
                        .. '"dep_time":"2026-12-19 16:00",'
                        .. '"arr_iata":"KIX","arr_terminal":"1",'
                        .. '"arr_gate":"9","arr_baggage":"2",'
                        .. '"arr_time":"2026-12-19 17:10",'
                        .. '"arr_actual":"2026-12-19 17:40",'
                        .. '"arr_delayed":30,'
                        .. '"status":"landed"}]}'
                end
            elseif req.url:find("adsbdb.com", 1, true) then
                _G.adsbdb_requests = (_G.adsbdb_requests or 0) + 1
                body = '{"response":{"flightroute":{'
                    .. '"airline":{"name":"Test Air"},'
                    .. '"origin":{"iata_code":"HND",'
                    .. '"icao_code":"RJTT","name":"Haneda",'
                    .. '"municipality":"Tokyo"},'
                    .. '"destination":{"iata_code":"KIX",'
                    .. '"icao_code":"RJBB","name":"Kansai",'
                    .. '"municipality":"Izumisano"}}}}'
            elseif req.url:find("adsb.fi", 1, true) then
                _G.adsbfi_requests = (_G.adsbfi_requests or 0) + 1
                body = '{"ac":['
                    .. '{"hex":"abc123","flight":"TEST1",'
                    .. '"lat":34.30,"lon":135.40,"alt_baro":20000,'
                    .. '"gs":400,"track":90,"seen_pos":1,'
                    .. '"r":"JA123A","t":"B789","squawk":"1200",'
                    .. '"baro_rate":500},'
                    .. '{"hex":"def456","flight":"TEST2",'
                    .. '"lat":34.43,"lon":135.24,'
                    .. '"alt_baro":"ground","seen_pos":1}'
                    .. '],"now":1}'
            elseif req.headers and req.headers["If-None-Match"] then
                return 1, 304, {}
            else
                body = tile_bytes
                if not body then return nil, "no fixture" end
            end
            req.sink(body)
            req.sink(nil)
            return 1, 200, { etag = '"smoke-etag"' }
        end,
    }
end
package.preload["ui/network/manager"] = function()
    return { isConnected = function() return true end }
end

os.execute("rm -rf /tmp/adsb_smoke && mkdir -p /tmp/adsb_smoke")

local function run_scheduled(limit)
    local n = 0
    while #scheduled > 0 and n < (limit or 500) do
        local fn = table.remove(scheduled, 1)
        fn()
        n = n + 1
    end
    return n
end

local passed, failed = 0, 0
local function check(name, cond, detail)
    if cond then
        passed = passed + 1
        print("ok - " .. name)
    else
        failed = failed + 1
        print("FAIL - " .. name .. " " .. tostring(detail))
    end
end

-- 自己更新の対象は実行中コードの場所から導出されるため、
-- 標準と違うフォルダ名で配置された状態を再現する。
local real_getinfo = debug.getinfo
debug.getinfo = function(level, what)
    return { source = "@/tmp/adsb_smoke/plugins/"
        .. "custom-name.koplugin/main.lua" }
end
local AdsBRadar = dofile("adsbradar.koplugin/main.lua")
debug.getinfo = real_getinfo
local plugin = AdsBRadar:new{
    ui = { menu = { registerToMainMenu = function() end } },
}
plugin:init()
local menu_items = {}
plugin:addToMainMenu(menu_items)
check("menu item", menu_items.adsbradar ~= nil)

plugin:open_frame()
local frame = plugin.frame
check("frame opened", frame ~= nil and not frame.closed)
check("landscape rotation", Screen._rot == 1)

run_scheduled(20)
check("fetch ok", frame.fetch_state == "ok", frame.fetch_state)
check("aircraft filtered", #frame.aircraft == 2, #frame.aircraft)
check("background missing before map update",
    frame.bg_state == "missing", frame.bg_state)

local bb = make_bb()
frame:paintTo(bb, 0, 0)
check("radar paints", bb.rects > 50, bb.rects)
check("buttons registered", #frame.buttons >= 8, #frame.buttons)

-- 最初の航空機記号の位置をタップして選択する。
local item = frame.radar_items and frame.radar_items[1]
check("radar items", item ~= nil)
if item then
    -- 1回目のタップは選択のみで、レーダー画面に留まる。
    frame:onTap({ pos = { x = item.x, y = item.y } })
    check("first tap selects", frame.selected_hex ~= nil)
    check("first tap stays on radar",
        frame.screen_id == "radar", frame.screen_id)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local summary_seen, hint_seen = false, false
    for _, d in ipairs(drawn_texts) do
        if d.text == "選択中" then summary_seen = true end
        if d.text == "もう一度タップで便詳細" then
            hint_seen = true
        end
    end
    check("selection summary shown", summary_seen and hint_seen)
    -- 同じ機体への2回目のタップで便詳細へ遷移し、
    -- 推定経路を1回だけ照会する。
    frame:onTap({ pos = { x = item.x, y = item.y } })
    check("second tap opens flight detail",
        frame.screen_id == "flight", frame.screen_id)
    run_scheduled(20)
    check("route fetched once", _G.adsbdb_requests == 1,
        _G.adsbdb_requests)
    check("route state done", frame.route_state ~= nil
        and frame.route_state.status == "done"
        and frame.route_state.route ~= nil)
    drawn_texts = {}
    local flight_bb = make_bb()
    frame:paintTo(flight_bb, 0, 0)
    local function flight_text(substr)
        for _, d in ipairs(drawn_texts) do
            if d.text:find(substr, 1, true) then return d end
        end
        return nil
    end
    check("flight title", flight_text("便詳細：TEST1") ~= nil)
    check("flight fields", flight_text("JA123A") ~= nil
        and flight_text("B789") ~= nil
        and flight_text("1200") ~= nil
        and flight_text("ICAOアドレス") ~= nil)
    check("flight sparkline title",
        flight_text("高度履歴") ~= nil)
    -- 最高・最低・現在はグラフ枠の外（見出し行）にある。
    -- 枠上端は見出し行の下（y=156）であり、統計はその上。
    local spark_stats = flight_text("最高")
    check("flight sparkline stats in header",
        spark_stats ~= nil
        and spark_stats.text
            == "最高 20000 ft / 最低 20000 ft / 現在 20000 ft"
        and spark_stats.y < 156
        and spark_stats.x > flight_text("高度履歴").x,
        spark_stats and spark_stats.text)
    check("flight sparkline span note",
        flight_text("過去約1分（欠測区間は線を引かない）") ~= nil)
    -- 経路は空港タブと同じ短い都市名で、省略記号を使わない。
    check("flight route labeled",
        flight_text("推定経路（adsbdb）") ~= nil
        and flight_text("Test Air") ~= nil
        and flight_text("出発：HND 羽田") ~= nil
        and flight_text("到着：KIX 関西") ~= nil)
    local flight_ellipsis = false
    for _, d in ipairs(drawn_texts) do
        if d.text:find("…", 1, true)
                or d.text:find("Izumisano", 1, true)
                or d.text:find("Tokyo", 1, true) then
            flight_ellipsis = true
        end
    end
    check("flight no ellipsis truncation", not flight_ellipsis)
    -- ラベルは濃い灰（#333=51）、値は黒。重要項目は太字。
    local function flight_exact(text)
        for _, d in ipairs(drawn_texts) do
            if d.text == text then return d end
        end
        return nil
    end
    check("flight label dark gray value black",
        flight_exact("コールサイン").fgcolor == 51
        and flight_exact("位置").fgcolor == 51
        and flight_exact("TEST1").fgcolor == 0
        and flight_exact("JA123A").fgcolor == 0)
    check("flight emphasized rows bold",
        flight_exact("TEST1").bold
        and flight_exact("20000 ft（FL200）").bold
        and flight_exact("+500 ft/min").bold
        and flight_exact("受信中（1秒前）").bold
        and not flight_exact("400 kt").bold
        and not flight_exact("JA123A").bold)
    -- 区切り線は1pxの中灰（空港タブの表と統一）。
    local flight_rule = false
    for _, r in ipairs(flight_bb.rect_list) do
        if r.h == 1 and r.w == 620 and r.color == 8 then
            flight_rule = true
        end
    end
    check("flight 1px rules", flight_rule)
    -- 免責注記は小さく、アクション行より上にある。
    local disclaimer = flight_text("コールサインからの推定")
    local requery = flight_exact("経路を再照会")
    local telemetry = flight_exact("テレメトリ更新")
    check("flight disclaimer small above actions",
        disclaimer ~= nil and disclaimer.size == 14
        and requery ~= nil and disclaimer.y < requery.y - 40)
    -- アクション行：左に経路を再照会、右にテレメトリ更新。
    -- レーダーへ戻るボタンは無い（下部タブと重複するため）。
    check("flight action row",
        requery ~= nil and telemetry ~= nil
        and requery.x < telemetry.x
        and requery.y == telemetry.y
        and flight_exact("レーダーへ戻る") == nil)
    -- 位置は既定で小数第3位。行タップでフル桁と切り替わる。
    check("flight position 3 decimals",
        flight_exact("34.300, 135.400") ~= nil)
    local pos_label = flight_exact("位置")
    frame:onTap({ pos = { x = 100, y = pos_label.y + 5 } })
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("flight position full on tap",
        flight_exact("34.300000, 135.400000") ~= nil)
    frame:onTap({ pos = { x = 100, y = pos_label.y + 5 } })
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("flight position back to 3 decimals",
        flight_exact("34.300, 135.400") ~= nil)
    -- テレメトリ更新でその場で航空機を取得し直す。
    local fetch_before = _G.adsbfi_requests or 0
    frame:onTap({ pos = { x = 1252, y = 948 } })
    run_scheduled(20)
    check("flight telemetry update fetches",
        (_G.adsbfi_requests or 0) > fetch_before
        and frame.fetch_state == "ok",
        tostring(fetch_before) .. "->"
            .. tostring(_G.adsbfi_requests) .. " "
            .. tostring(frame.fetch_state) .. " "
            .. tostring(frame.fetch_error))
    -- 鮮度は「受信中（N秒前）」のみ。
    check("flight freshness simple",
        flight_text("受信中（1秒前）") ~= nil
        and flight_text("位置情報") == nil)
    -- 4文字レターコードは表示しない。
    check("flight route no icao code",
        flight_text("RJTT") == nil
        and flight_text("RJBB") == nil)
    check("flight route caveat",
        flight_text("コールサインからの推定") ~= nil)
    -- 履歴が蓄積されていること。
    check("history recorded",
        #frame.history:points("abc123") >= 1)
    -- 再び開いてもキャッシュで照会しない。
    frame:_on_tab("radar")
    check("back to radar", frame.screen_id == "radar")
    frame:_on_tab("flight")
    run_scheduled(20)
    check("route cache no refetch", _G.adsbdb_requests == 1,
        _G.adsbdb_requests)
    frame:_on_tab("radar")
end

-- レンジ切替。
frame:_set_range(30)
run_scheduled(20)
check("range switch fetch", frame.range_km == 30
    and frame.fetch_state == "ok")

-- セレクタ／プロファイル／設定／情報の描画。
for _, screen in ipairs(
        { "selector", "profiles", "settings", "info", "radar" }) do
    frame.screen_id = screen
    local b = make_bb()
    frame:paintTo(b, 0, 0)
    check("paint " .. screen, b.rects > 5, b.rects)
end

-- 状態への直接呼び出しによるプロファイル追加／編集／削除。
frame:_save_edited_profile(nil, {
    name = "テスト空域", lat = "35.0", lon = "139.0",
    range_km = "30",
})
check("profile created",
    #frame.profile_state.user_profiles == 1)
local created = frame.profile_state.user_profiles[1]
frame:_select_profile(created.id, true)
run_scheduled(20)
check("profile selected", frame:_current_profile().id == created.id)
frame:_duplicate_profile(created)
check("profile duplicated",
    #frame.profile_state.user_profiles == 2)

-- 現在のプロファイルの地図更新（全タイルがフィクスチャを返す）。
if tile_bytes then
    frame.screen_id = "settings"
    local tiles = frame:_map_update_targets("current")
    check("map targets", #tiles == 52, #tiles)
    frame:_start_map_update(tiles)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local progress_seen = false
    for _, d in ipairs(drawn_texts) do
        if d.text:find("地図を更新中", 1, true) then
            progress_seen = true
        end
    end
    check("map progress banner paints", progress_seen)
    run_scheduled(300)
    check("map update done", frame.map_update == nil)
    -- 完了通知は5秒で自動的に消える（モックではタイマーを
    -- 実行した時点で期限切れになる）。残り続けないこと。
    check("map notice auto-expired", frame.notice == nil,
        frame.notice)
    frame.screen_id = "radar"
    frame:_ensure_background()
    run_scheduled(20)
    check("background ready after update",
        frame.bg_state == "ready", frame.bg_state)
    local b = make_bb()
    frame:paintTo(b, 0, 0)
    check("radar paints with background", b.rects > 100, b.rects)
    -- 2回目の更新：ETag 304の経路。
    frame:_start_map_update(tiles)
    run_scheduled(300)
    check("map update 304 done", frame.map_update == nil)
    frame:_verify_tile_cache()
    check("verify notice",
        frame.notice:find("正常", 1, true) ~= nil, frame.notice)
else
    print("SKIP: no fixture tile for map update smoke")
end

-- 文字の切り詰め検証（2026-12-19実機確認の再発防止）：
-- レンジボタン・出典・選択中情報が省略記号なしで描かれること。
frame.screen_id = "radar"
-- ラベル描画の検証用に機体を1機置く。
frame.aircraft = { {
    hex = "abc123", callsign = "TEST1",
    lat = 35.0, lon = 139.0, x_km = 10, y_km = 10,
    alt_ft = 5000, gs_kt = 250, dist_km = 14,
    freshness = "fresh", ground = false, track_deg = 90,
} }
frame.selected_hex = nil
drawn_texts = {}
local radar_bb = make_bb()
frame:paintTo(radar_bb, 0, 0)
local function drawn_exact(text)
    for _, d in ipairs(drawn_texts) do
        if d.text == text then return d end
    end
    return nil
end
check("range button not truncated",
    drawn_exact("10 km") ~= nil
    and drawn_exact("200 km") ~= nil)
check("range button font small",
    drawn_exact("10 km").size <= 19, drawn_exact("10 km").size)
-- レンジボタンの文字は四角の中央にある。
-- ボタン矩形はy=152、h=64、文字寸法19のため中央は174である。
check("range button text centered",
    drawn_exact("10 km").y == 174,
    drawn_exact("10 km").y)
-- 座標・レンジ・機体数は表示しない。
local coords_seen = false
for _, d in ipairs(drawn_texts) do
    if d.text:match("^%d+%.%d+, %d+%.%d+") then
        coords_seen = true
    end
end
check("no coords/range/count on radar", not coords_seen)
-- クレジットは下部タブ「閉じる」（x>=1086、y>=1000）の真上。
local credit = drawn_exact("航空機: adsb.fi Open Data")
check("credits above close tab",
    credit ~= nil and credit.y < 1000 and credit.y > 900
    and credit.x > 900,
    credit and (credit.x .. "," .. credit.y))
check("credit map not truncated", drawn_exact(
    "地図: 国土地理院 最適化ベクトルタイル（加工）") ~= nil)
check("credit adsb not truncated",
    drawn_exact("航空機: adsb.fi Open Data") ~= nil)
check("credit font small", drawn_exact(
    "航空機: adsb.fi Open Data").size <= 13)
local ellipsis = 0
for _, d in ipairs(drawn_texts) do
    if d.text:find("…", 1, true)
            and not d.text:find("取得中", 1, true)
            and not d.text:find("生成中", 1, true) then
        ellipsis = ellipsis + 1
    end
end
check("no truncation ellipsis on radar", ellipsis == 0, ellipsis)
-- 飛行機ラベル：白地の矩形を敷かず、白い縁取りで描くこと。
-- ラベル矩形の高さは行間18×3行＋4＝58であり、その高さの
-- 白矩形が無いこと、白文字の縁取りが描かれていることで確かめる。
local label_white_rect = 0
for _, r in ipairs(radar_bb.rect_list) do
    if r.color == 15 and r.h == 58 and r.w < 300 then
        label_white_rect = label_white_rect + 1
    end
end
check("label has no opaque white box", label_white_rect == 0,
    label_white_rect)
local halo_count, label_ys = 0, {}
for _, d in ipairs(drawn_texts) do
    if d.text == "TEST1" and d.fgcolor == 15 then
        halo_count = halo_count + 1
    end
    if (d.text == "TEST1" or d.text == "5000ft")
            and d.fgcolor == 0 then
        label_ys[d.text] = d.y
    end
end
check("label halo painted", halo_count >= 4, halo_count)
-- 行間が文字サイズ15の1.2倍以上あること（被り防止）。
check("label line spacing wide enough",
    label_ys["TEST1"] ~= nil and label_ys["5000ft"] ~= nil
    and label_ys["5000ft"] - label_ys["TEST1"] >= 18
    and label_ys["5000ft"] - label_ys["TEST1"] <= 21,
    label_ys["5000ft"] and label_ys["TEST1"]
        and (label_ys["5000ft"] - label_ys["TEST1"]))
-- レーダーUI改修（v1.2.2）：北表示は外周リングの外側余白、
-- レンジ数値は北東軸、アクティブなレンジボタンは黒塗り反転、
-- クレジットはタブとの間に余白を持つ。
do
    local north = drawn_exact("N")
    check("north outside ring in margin",
        north ~= nil and north.y > 86
        and north.y + north.size < 140
        and north.x > 500 and north.x < 600,
        north and (north.x .. "," .. north.y))
    local ring_label = drawn_exact("15")
    check("range labels on NE axis",
        ring_label ~= nil and ring_label.x > 544
        and ring_label.y < 560,
        ring_label and (ring_label.x .. "," .. ring_label.y))
    -- レンジ数値はリングに接せず、軸に沿って内側にある。
    -- 中心（544,560）、15kmリング半径210px。
    local ring_cx = ring_label.x
        + math.floor(#ring_label.text * ring_label.size * 0.2)
    local ring_cy = ring_label.y
        + math.floor(ring_label.size / 2)
    local ring_dist = math.sqrt((ring_cx - 544) ^ 2
        + (ring_cy - 560) ^ 2)
    check("range label inside ring",
        ring_dist < 210 - 8 and ring_dist > 210 - 60,
        ring_dist)
    local active_fill, active_text = false, false
    for _, r in ipairs(radar_bb.rect_list) do
        if r.color == 0 and r.w == 156 and r.h == 64
                and r.x == 1276 and r.y == 152 then
            active_fill = true
        end
    end
    for _, d in ipairs(drawn_texts) do
        if d.text == "30 km" and d.fgcolor == 15 then
            active_text = true
        end
    end
    check("active range button inverted",
        active_fill and active_text)
    check("credits padding above tabs",
        credit ~= nil and 1000 - (credit.y + credit.size) >= 24,
        credit and credit.y)
    -- 選択中ブロック：見出しとラベル付き行。
    frame.aircraft[1].type_code = "B789"
    frame.aircraft[1].baro_rate_fpm = -768
    frame.selected_hex = "abc123"
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("selected block header and rows",
        drawn_exact("TEST1  B789") ~= nil
        and drawn_exact("距離・方位") ~= nil
        and drawn_exact("高度・昇降率") ~= nil
        and drawn_exact("速度・針路") ~= nil
        and drawn_exact("ICAO") ~= nil
        and drawn_exact("abc123") ~= nil
        and drawn_exact("もう一度タップで便詳細") ~= nil)
    -- ラベル列と値列のX座標が分離され、重ならないこと。
    local function mock_text_w(d)
        return math.floor(#d.text * d.size * 0.4)
    end
    local sel_label = drawn_exact("距離・方位")
    local sel_value = nil
    for _, d in ipairs(drawn_texts) do
        if d.text:match("^14%.0 km /") then sel_value = d end
    end
    check("selected label value columns separated",
        sel_label ~= nil and sel_value ~= nil
        and sel_value.x
            >= sel_label.x + mock_text_w(sel_label) + 10
        and sel_value.y == sel_label.y,
        tostring(sel_label and sel_label.x) .. "/"
            .. tostring(sel_value and sel_value.x))
    -- 選択記号は二重円で、非選択より多くの黒矩形を描く。
    local L = frame:_layout()
    local sel_bb, plain_bb = make_bb(), make_bb()
    frame:_paint_aircraft_symbol(sel_bb, L, {
        ac = frame.aircraft[1], x = 400, y = 400 })
    frame.selected_hex = nil
    frame:_paint_aircraft_symbol(plain_bb, L, {
        ac = frame.aircraft[1], x = 400, y = 400 })
    check("selected marker emphasized",
        sel_bb.rects > plain_bb.rects,
        sel_bb.rects .. " vs " .. plain_bb.rects)
    -- 近接した2機のラベルは両方残り、片方だけオフセットして
    -- 引き出し線を持つ。3段の内容は省略されない。
    frame.aircraft = {
        { hex = "aaa111", callsign = "AAA111", lat = 35.0,
          lon = 139.0, x_km = 10, y_km = 10, alt_ft = 5000,
          gs_kt = 250, dist_km = 14, freshness = "fresh",
          ground = false, track_deg = 90 },
        { hex = "bbb222", callsign = "BBB222", lat = 35.0,
          lon = 139.0, x_km = 10.6, y_km = 10, alt_ft = 6000,
          gs_kt = 260, dist_km = 15, freshness = "fresh",
          ground = false, track_deg = 90 },
    }
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local leaders, placed = 0, 0
    for _, rect in pairs(frame.label_rects or {}) do
        placed = placed + 1
        if rect.leader then leaders = leaders + 1 end
    end
    check("colliding labels offset with leader",
        placed == 2 and leaders == 1,
        placed .. " placed, " .. leaders .. " leaders")
    check("both three-line labels drawn",
        drawn_exact("AAA111") ~= nil
        and drawn_exact("BBB222") ~= nil
        and drawn_exact("5000ft") ~= nil
        and drawn_exact("6000ft") ~= nil
        and drawn_exact("250kt") ~= nil
        and drawn_exact("260kt") ~= nil)
    -- 密集エリア（同一地点付近に6機）でも候補探索で全ラベルが
    -- 重ならずに置かれ、オフセット分には引き出し線が付く。
    frame.aircraft = {}
    for i = 1, 6 do
        frame.aircraft[i] = {
            hex = "dense" .. i, callsign = "DENSE" .. i,
            lat = 35.0, lon = 139.0,
            x_km = 10 + i * 0.3, y_km = 10,
            alt_ft = 4000 + i * 500, gs_kt = 240 + i,
            dist_km = 14 + i, freshness = "fresh",
            ground = false, track_deg = 90,
        }
    end
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local dense_rects, dense_leaders = {}, 0
    for _, rect in pairs(frame.label_rects or {}) do
        dense_rects[#dense_rects + 1] = rect
        if rect.leader then
            dense_leaders = dense_leaders + 1
        end
    end
    local dense_overlap = false
    for i = 1, #dense_rects do
        for j = i + 1, #dense_rects do
            local a, b = dense_rects[i], dense_rects[j]
            if a.x < b.x + b.w and b.x < a.x + a.w
                    and a.y < b.y + b.h
                    and b.y < a.y + a.h then
                dense_overlap = true
            end
        end
    end
    check("dense labels all placed with leaders",
        #dense_rects == 6 and dense_leaders >= 4
        and not dense_overlap
        and drawn_exact("DENSE1") ~= nil
        and drawn_exact("DENSE6") ~= nil,
        #dense_rects .. " placed, "
            .. dense_leaders .. " leaders")
    frame.aircraft = { frame.aircraft[1] }
    frame.aircraft[1].hex = "abc123"
    frame.aircraft[1].callsign = "TEST1"
end
-- 一時通知は期限切れで消え、破損警告は戻ること。
frame:_set_notice("一時通知テスト")
check("transient notice set", frame.notice == "一時通知テスト")
run_scheduled(100)
check("transient notice expired", frame.notice == nil,
    frame.notice)
frame.profiles_corrupt = true
frame:_set_notice("一時通知テスト2")
run_scheduled(100)
check("corrupt warning restored after expiry",
    frame.notice ~= nil
    and frame.notice:find("壊れている", 1, true) ~= nil,
    frame.notice)
frame.profiles_corrupt = false
frame:_set_notice(nil)
-- 設定：3ページ構成（1/3空域・表示、2/3取得・電源、
-- 3/3地図・キャッシュ・情報）であり、全ページで項目行と
-- セクション見出しのフォントサイズが統一されること。
frame.screen_id = "settings"
frame.settings_page = 1
drawn_texts = {}
frame:paintTo(make_bb(), 0, 0)
check("settings page 1 of 3 contents",
    drawn_exact("1 / 3") ~= nil
    and drawn_exact("空域") ~= nil
    and drawn_exact("表示") ~= nil
    and drawn_exact("　プロファイル一覧・追加・編集") ~= nil
    and drawn_exact("　レンジ変更を既定値へ書き戻す") ~= nil
    and drawn_exact("　ダークモード") ~= nil
    and drawn_exact("　ラベル最大数") ~= nil
    and drawn_exact("　地上機を表示") ~= nil
    and drawn_exact("　単位") ~= nil
    and drawn_exact("　　海岸線・水域") ~= nil
    and drawn_exact("　　行政界") ~= nil
    and drawn_exact("　　道路") ~= nil
    and drawn_exact("　　鉄道") ~= nil
    and drawn_exact("　　河川") ~= nil
    and drawn_exact("取得・電源") == nil
    and drawn_exact("地図・キャッシュ") == nil
    and drawn_exact("情報") == nil)
local page1_label_size = drawn_exact("　ダークモード").size
local page1_section_size = drawn_exact("空域").size
frame.settings_page = 2
drawn_texts = {}
frame:paintTo(make_bb(), 0, 0)
check("settings page 2 of 3 contents",
    drawn_exact("2 / 3") ~= nil
    and drawn_exact("取得・電源") ~= nil
    and drawn_exact("　取得間隔（常時給電）") ~= nil
    and drawn_exact("　取得間隔（電池）") ~= nil
    and drawn_exact("　電源モード") ~= nil
    and drawn_exact("　明るさ") ~= nil
    and drawn_exact("　AirLabs API を使う") ~= nil
    and drawn_exact("　　AirLabsキー") ~= nil
    and drawn_exact("　　コードシェア便を集約") ~= nil
    and drawn_exact("　　10分以上前の過去便を非表示") ~= nil
    and drawn_exact("　空港発着の自動更新（10分ごと）") ~= nil
    and drawn_exact("空域") == nil
    and drawn_exact("地図・キャッシュ") == nil
    and drawn_exact("情報") == nil
    and drawn_exact("　キャッシュ合計") == nil)
-- 長い右寄せ値（自動（充電で切替））の行は、通常行より
-- 垂直余白が大きい（行の高さで確かめる）。
local function row_button_h(label)
    local d = drawn_exact(label)
    if not d then return nil end
    for _, b in ipairs(frame.buttons) do
        if d.y >= b.rect.y and d.y < b.rect.y + b.rect.h
                and b.rect.w > 1000 then
            return b.rect.h
        end
    end
    return nil
end
check("settings long value row taller",
    drawn_exact("自動（充電で切替）") ~= nil
    and row_button_h("　電源モード") == 70
    and row_button_h("　取得間隔（常時給電）") == 60,
    tostring(row_button_h("　電源モード")) .. "/"
        .. tostring(row_button_h("　取得間隔（常時給電）")))
local page2_label_size = drawn_exact("　明るさ").size
local page2_section_size = drawn_exact("取得・電源").size
frame.settings_page = 3
drawn_texts = {}
frame:paintTo(make_bb(), 0, 0)
local cache_label = drawn_exact("　キャッシュ合計")
local info_section = drawn_exact("情報")
local info_row = drawn_exact("　出典・利用条件")
check("settings page 3 of 3 contents",
    drawn_exact("3 / 3") ~= nil
    and drawn_exact("地図・キャッシュ") ~= nil
    and drawn_exact("　現在の空域の地図を更新") ~= nil
    and drawn_exact("　全空域の地図を更新") ~= nil
    and drawn_exact("　空港・滑走路オーバーレイ") ~= nil
    and drawn_exact("　　空港データ（タップで再読込）") ~= nil
    and cache_label ~= nil
    and info_section ~= nil
    and drawn_exact("　アップデートを確認") ~= nil
    and info_row ~= nil
    and drawn_exact("空域") == nil
    and drawn_exact("取得・電源") == nil
    and cache_label.y < info_section.y
    and info_section.y < info_row.y
    and info_row.y + info_row.size <= 920 - 12,
    tostring(cache_label and cache_label.y) .. "/"
        .. tostring(info_section and info_section.y))
check("settings font sizes uniform across pages",
    page1_label_size == 19
    and page2_label_size == page1_label_size
    and drawn_exact("　キャッシュ合計").size
        == page1_label_size
    and page1_section_size == 18
    and page2_section_size == page1_section_size
    and drawn_exact("地図・キャッシュ").size
        == page1_section_size,
    page1_label_size .. "/" .. page2_label_size)

-- 設定行の右端値整列、ページ送りの高さ統一、明るさ行、
-- 出典・利用条件の折り返しと重なり解消（v1.2.4／v1.2.5）。
do
    local function mock_w(d)
        return math.floor(#d.text * d.size * 0.4)
    end
    local function button_rect_for(text)
        local d = drawn_exact(text)
        if not d then return nil end
        for _, b in ipairs(frame.buttons) do
            if d.x >= b.rect.x and d.x < b.rect.x + b.rect.w
                    and d.y >= b.rect.y
                    and d.y < b.rect.y + b.rect.h then
                return b.rect
            end
        end
        return nil
    end
    -- 右端値はすべて同じ右端（1396）に揃う。
    local aligned, seen = true, 0
    for _, d in ipairs(drawn_texts) do
        if (d.text == "ON" or d.text == "OFF"
                or d.text == "開く" or d.text == "実行"
                or d.text == "v1.2.6") and d.y < 920 then
            seen = seen + 1
            if d.x + mock_w(d) ~= 1396 then aligned = false end
        end
    end
    check("settings values right aligned",
        aligned and seen >= 5, seen)
    local prev_rect = button_rect_for("前へ")
    frame.settings_page = 1
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local next_rect = button_rect_for("次へ")
    check("settings pager heights equal",
        prev_rect ~= nil and next_rect ~= nil
        and prev_rect.h == next_rect.h
        and prev_rect.y == next_rect.y,
        tostring(prev_rect and prev_rect.h) .. "/"
            .. tostring(next_rect and next_rect.h))
    -- 明るさ：電源デバイスが使えない環境では無効表示。
    frame.settings_page = 2
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("brightness disabled without frontlight",
        drawn_exact("　明るさ") ~= nil
        and drawn_exact("利用不可") ~= nil)
    -- 電源デバイスを差し替え、左右タップと上下限を確かめる。
    local DeviceMock = require("device")
    local orig_power = DeviceMock.getPowerDevice
    local fl = { intensity = 12 }
    DeviceMock.getPowerDevice = function()
        return {
            getCapacity = function() return 80 end,
            isCharging = function() return true end,
            frontlightIntensity = function()
                return fl.intensity end,
            fl_min_intensity = 0, fl_max_intensity = 24,
            setIntensity = function(_, v) fl.intensity = v end,
        }
    end
    drawn_texts = {}
    local bright_bb = make_bb()
    frame:paintTo(bright_bb, 0, 0)
    local blabel = drawn_exact("　明るさ")
    check("brightness percent shown",
        blabel ~= nil and drawn_exact("50%") ~= nil)
    -- 「-」「+」とバーの左右余白が広く、ラベル・現在値と
    -- 近づきすぎないこと（誤タップ防止）。
    local minus = drawn_exact("-")
    local plus = drawn_exact("+")
    local percent = drawn_exact("50%")
    local bar_rect = nil
    for _, r in ipairs(bright_bb.rect_list) do
        if r.h == 2 and r.w > 400 and minus
                and math.abs(r.y - minus.y) < 40 then
            bar_rect = r
        end
    end
    check("brightness slider side margins wide",
        minus ~= nil and plus ~= nil and percent ~= nil
        and bar_rect ~= nil
        and bar_rect.x - (minus.x + mock_w(minus)) >= 24
        and plus.x - (bar_rect.x + bar_rect.w) >= 24
        and percent.x - (plus.x + mock_w(plus)) >= 24
        and minus.x - (blabel.x + mock_w(blabel)) >= 40,
        tostring(bar_rect and bar_rect.x) .. "/"
            .. tostring(minus and minus.x) .. "/"
            .. tostring(plus and plus.x))
    frame:onTap({ pos = { x = 1200, y = blabel.y + 2 } })
    check("brightness right tap brightens",
        fl.intensity == 14, fl.intensity)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("brightness percent follows actual",
        drawn_exact("58%") ~= nil)
    frame:onTap({ pos = { x = 200, y = blabel.y + 2 } })
    check("brightness left tap dims",
        fl.intensity == 12, fl.intensity)
    fl.intensity = 24
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    frame:onTap({ pos = { x = 1200, y = blabel.y + 2 } })
    check("brightness stops at max", fl.intensity == 24,
        fl.intensity)
    fl.intensity = 0
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    frame:onTap({ pos = { x = 200, y = blabel.y + 2 } })
    check("brightness stops at min", fl.intensity == 0,
        fl.intensity)
    check("brightness not persisted",
        settings_store.brightness == nil
        and frame.settings:get("brightness") == nil)
    DeviceMock.getPowerDevice = orig_power

    -- 出典・利用条件：全ページを通して行が重ならず、パスが
    -- 左ペイン内に収まり、省略記号が出ないこと。
    frame.screen_id = "info"
    frame.info_page = 1
    local all_left, pages_seen = {}, 0
    local overlap, intrusion, ellipsis = false, false, false
    local back_gap, pager_h_equal = false, true
    for _ = 1, 4 do
        drawn_texts = {}
        frame:paintTo(make_bb(), 0, 0)
        pages_seen = frame.info_page
        local left = {}
        for _, d in ipairs(drawn_texts) do
            if d.y < 904 and d.x < 880
                    and d.text ~= "出典・利用条件" then
                left[#left + 1] = d
                all_left[#all_left + 1] = d.text
            end
            if d.y < 1000 and d.text:find("…", 1, true)
                    and not d.text:find("取得中", 1, true) then
                ellipsis = d.text
            end
        end
        table.sort(left, function(a, b) return a.y < b.y end)
        for i = 2, #left do
            if left[i].y - left[i - 1].y < left[i - 1].size then
                overlap = true
            end
        end
        for _, d in ipairs(left) do
            if d.x + mock_w(d) > 857 then intrusion = true end
        end
        local status = nil
        for _, d in ipairs(drawn_texts) do
            if d.text:find("データ取得状態", 1, true) then
                status = d
            end
        end
        local back_rect = button_rect_for("設定へ戻る")
        if back_rect and status
                and status.y + status.size < back_rect.y
                and back_rect.y + back_rect.h <= 1000 - 16 then
            back_gap = true
        end
        local next_text = drawn_exact("次へ")
        if not next_text then break end
        local nr = button_rect_for("次へ")
        if not nr or not back_rect or nr.h ~= back_rect.h
                or nr.y ~= back_rect.y then
            pager_h_equal = false
        end
        frame:onTap({ pos = {
            x = next_text.x + 2, y = next_text.y + 2 } })
    end
    local joined = table.concat(all_left, ""):gsub(" ", "")
    check("info left pane paged", pages_seen >= 2, pages_seen)
    check("info lines do not overlap", not overlap)
    check("info path wraps within left pane",
        not intrusion and joined:find(
            "/tmp/adsb_smoke/settings/adsbradar/"
                .. "airports_jp.json", 1, true) ~= nil)
    check("info three blocks present",
        joined:find("出典・ライセンス", 1, true) ~= nil
        and joined:find("API・データ注記", 1, true) ~= nil
        and joined:find("配置パス", 1, true) ~= nil)
    check("info no ellipsis truncation", not ellipsis, ellipsis)
    check("info back status tab gaps",
        back_gap and pager_h_equal)
    frame.screen_id = "settings"
    frame.settings_page = 2
    frame.info_page = 1
end

-- 非ブロッキング照会：偽トランスポートで成功・中止・離脱を確かめる。
do
    local body = '{"response":{"flightroute":{'
        .. '"airline":{"name":"Test Air"},'
        .. '"origin":{"iata_code":"HND","icao_code":"RJTT",'
        .. '"name":"Haneda","municipality":"Tokyo"},'
        .. '"destination":{"iata_code":"KIX",'
        .. '"icao_code":"RJBB","name":"Kansai",'
        .. '"municipality":"Izumisano"}}}}'
    local response = "HTTP/1.1 200 OK\r\n"
        .. "Content-Type: application/json\r\n"
        .. "Content-Length: " .. #body .. "\r\n\r\n" .. body
    local function fake_factory(state)
        return function(host, port)
            local conn = {}
            function conn:connect_step() return "done" end
            function conn:handshake_step() return "done" end
            function conn:send_step(data)
                state.request = data
                return "done"
            end
            function conn:receive_step()
                if not state.deliver then return "wait" end
                if state.sent then return "closed" end
                state.sent = true
                return "data", response
            end
            function conn:close() state.closed = true end
            state.conn = conn
            return conn
        end
    end
    frame.screen_id = "flight"
    -- 成功：照会中は中止ボタンが出て、完了で結果が入る。
    local ok_state = { deliver = true }
    frame.route_transport_factory = fake_factory(ok_state)
    frame:_fetch_route("TEST7", true)
    check("async route fetching",
        frame.route_state.status == "fetching")
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("cancel button while fetching",
        drawn_exact("照会を中止") ~= nil
        and drawn_exact("経路を再照会") == nil)
    run_scheduled(50)
    check("async route done",
        frame.route_state.status == "done"
        and frame.route_state.route ~= nil
        and frame.route_state.route.origin.iata == "HND",
        frame.route_state.status)
    check("async route request sent",
        ok_state.request ~= nil
        and ok_state.request:find(
            "GET /v0/callsign/TEST7", 1, true) ~= nil)
    check("async route conn closed", ok_state.closed == true)
    -- 中止ボタン：結果が後から届いても表示・キャッシュに入らない。
    local cancel_state = { deliver = false }
    frame.route_transport_factory = fake_factory(cancel_state)
    frame:_fetch_route("TEST9", true)
    run_scheduled(10)
    check("async route waiting",
        frame.route_state.status == "fetching"
        and frame.route_job ~= nil)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local cancel_text = drawn_exact("照会を中止")
    check("cancel button present", cancel_text ~= nil)
    if cancel_text then
        frame:onTap({ pos = {
            x = cancel_text.x + 2, y = cancel_text.y + 2 } })
    end
    check("route cancelled by button",
        frame.route_state.status == "cancelled"
        and frame.route_job == nil
        and cancel_state.closed == true,
        frame.route_state.status)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("cancelled message shown",
        drawn_exact("照会を中止した。") ~= nil)
    cancel_state.deliver = true
    run_scheduled(50)
    check("cancelled result discarded",
        frame.route_state.status == "cancelled"
        and frame.route_cache["TEST9"] == nil)
    -- 照会中に戻る：中止され、結果は捨てられる。
    local leave_state = { deliver = false }
    frame.route_transport_factory = fake_factory(leave_state)
    frame:_fetch_route("TEST8", true)
    run_scheduled(10)
    check("async route waiting before leave",
        frame.route_state.status == "fetching")
    frame:_on_tab("radar")
    check("leave cancels route query",
        frame.screen_id == "radar"
        and frame.route_job == nil
        and leave_state.closed == true)
    leave_state.deliver = true
    run_scheduled(50)
    check("left result discarded",
        frame.route_state.status == "cancelled"
        and frame.route_cache["TEST8"] == nil)
    frame.route_transport_factory = nil
    frame.screen_id = "flight"
end

-- 推定経路は短い都市名で1行に収める。辞書に無い空港の
-- 長い名称は折り返して全文を出し、省略記号で切らない。
do
    frame.screen_id = "flight"
    frame.route_state = {
        callsign = "TEST1", status = "done",
        route = {
            airline = "Test Air",
            origin = {
                iata = "PVG",
                name = "Shanghai Pudong International Airport",
                municipality = "Shanghai",
            },
            destination = {
                iata = "XYZ",
                name = string.rep(
                    "Some Extremely Long Airport Name ", 6),
                municipality = "Nowhere",
            },
        },
    }
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local short_seen, route_lines, route_ellipsis =
        false, 0, 0
    for _, d in ipairs(drawn_texts) do
        if d.text == "出発：PVG 上海浦東" then
            short_seen = true
        end
        if d.text:find("到着：XYZ", 1, true)
                or d.text:find("Long Airport Name", 1, true) then
            route_lines = route_lines + 1
        end
        if d.text:find("…", 1, true) then
            route_ellipsis = route_ellipsis + 1
        end
    end
    check("route short name single line", short_seen)
    check("route long name wraps without ellipsis",
        route_lines >= 2 and route_ellipsis == 0,
        route_lines)
    -- 推定経路ブロックの行間が広げられていること。
    local airline_line = drawn_exact("Test Air")
    local origin_line = drawn_exact("出発：PVG 上海浦東")
    check("route block line spacing widened",
        airline_line ~= nil and origin_line ~= nil
        and origin_line.y - airline_line.y >= 44,
        tostring(airline_line and airline_line.y) .. "/"
            .. tostring(origin_line and origin_line.y))
end

-- 信号消失：機体が居なくても最終既知と履歴を表示する。
frame.aircraft = {}
frame.screen_id = "flight"
drawn_texts = {}
frame:paintTo(make_bb(), 0, 0)
local lost_seen = false
for _, d in ipairs(drawn_texts) do
    if d.text:find("信号消失", 1, true) then
        lost_seen = true
    end
end
check("signal lost state", lost_seen)
local lost_simple = false
for _, d in ipairs(drawn_texts) do
    if d.text:match("^信号消失：%d+秒前$") then
        lost_simple = true
    end
    if d.text:find("最終既知", 1, true) then
        lost_simple = false
    end
end
check("signal lost freshness simple", lost_simple)
-- 未選択の便詳細はプレースホルダを表示する。
local saved_detail = frame.detail_ac
frame.detail_ac = nil
drawn_texts = {}
frame:paintTo(make_bb(), 0, 0)
local placeholder_seen = false
for _, d in ipairs(drawn_texts) do
    if d.text:find("機体が選択されていない", 1, true) then
        placeholder_seen = true
    end
end
check("flight placeholder", placeholder_seen)
frame.detail_ac = saved_detail

--------------------------------------------------------------------------
-- Phase 3：空港オーバーレイ、キャッシュ管理、自己更新
--------------------------------------------------------------------------

do
    local function write_file(path, text)
        local f = assert(io.open(path, "wb"))
        f:write(text)
        f:close()
    end
    local function read_file(path)
        local f = io.open(path, "rb")
        if not f then return nil end
        local text = f:read("*a")
        f:close()
        return text
    end
    local function last_shown()
        return shown[#shown]
    end
    local function settings_row(label_part)
        for _, row in ipairs(frame:_settings_rows()) do
            if row.label and row.label:find(label_part, 1, true) then
                return row
            end
        end
        return nil
    end

    -- 空港データの配置と読み込み。
    local airports_path =
        "/tmp/adsb_smoke/settings/adsbradar/airports_jp.json"
    local fixture_json = '{"meta":{"source":"OurAirports",'
        .. '"generated_at":"2026-12-19","country":"JP"},'
        .. '"airports":['
        .. '{"ident":"RJBB","name":"Kansai International",'
        .. '"type":"large_airport","lat":34.427299,'
        .. '"lon":135.244003,"iata":"KIX",'
        .. '"municipality":"Izumisano"},'
        .. '{"ident":"RJZZ","name":"Small Field",'
        .. '"type":"small_airport","lat":34.16,"lon":135.41,'
        .. '"iata":"","municipality":"Kimino"}],'
        .. '"runways":['
        .. '{"airport":"RJBB","le":"06R","he":"24L",'
        .. '"le_lat":34.42,"le_lon":135.23,'
        .. '"he_lat":34.435,"he_lon":135.258,'
        .. '"length_ft":9843,"closed":false},'
        .. '{"airport":"RJZZ","le":"09","he":"27",'
        .. '"le_lat":34.16,"le_lon":135.40,'
        .. '"he_lat":34.16,"he_lon":135.42,'
        .. '"length_ft":2000,"closed":false}]}'
    write_file(airports_path, fixture_json)
    frame:_load_airports()
    check("airports loaded", frame.airports_state == "ready"
        and #frame.airports.airports == 2,
        frame.airports_state)
    check("airports status text",
        frame:_airports_status_text():find("2件", 1, true) ~= nil
        and frame:_airports_status_text()
            :find("2026-12-19", 1, true) ~= nil,
        frame:_airports_status_text())

    -- 50kmではコード、30km・10kmでは名称が描かれる。
    frame:_select_profile("builtin_misato", true)
    frame:_set_range(50)
    run_scheduled(20)
    frame.screen_id = "radar"
    -- 航空機ラベルとの衝突で空港ラベルが落ちないよう機体を除く。
    frame.aircraft = {}
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport code label at 50km",
        drawn_exact("KIX") ~= nil)
    frame:_set_range(30)
    run_scheduled(20)
    frame.aircraft = {}
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport name label at 30km",
        drawn_exact("Small Field") ~= nil
        and drawn_exact("KIX") == nil)
    frame:_set_range(10)
    run_scheduled(20)
    frame.aircraft = {}
    drawn_texts = {}
    local runway_bb = make_bb()
    frame:paintTo(runway_bb, 0, 0)
    check("airport runway label at 10km",
        drawn_exact("Small Field") ~= nil)
    -- トグルOFFでは描かれない。
    frame.settings:set("show_airports", false)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport overlay toggle off",
        drawn_exact("Small Field") == nil)
    frame.settings:set("show_airports", true)
    -- 未配置と破損では黙って無効になり、状態行に出る。
    os.remove(airports_path)
    frame:_load_airports()
    check("airports missing state",
        frame.airports_state == "missing"
        and frame:_airports_status_text():find("未配置", 1, true)
            ~= nil
        and frame:_airports_status_text():find(
            "/tmp/adsb_smoke/settings/adsbradar/airports_jp.json",
            1, true) ~= nil,
        frame:_airports_status_text())
    local status_row = settings_row("空港データ")
    check("airports missing settings row", status_row ~= nil
        and status_row.value:find(
            "/tmp/adsb_smoke/settings/adsbradar/airports_jp.json",
            1, true) ~= nil,
        status_row and status_row.value)
    -- 情報画面にも期待配置先のフルパスが出る。
    frame.screen_id = "info"
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local path_seen = false
    for _, d in ipairs(drawn_texts) do
        if d.text:find("airports_jp.json", 1, true)
                and d.text:find("/tmp/adsb_smoke", 1, true) then
            path_seen = true
        end
    end
    check("info shows expected airports path", path_seen)
    check("info title and PD and device panel",
        drawn_exact("出典・利用条件") ~= nil
        and drawn_exact("端末情報") ~= nil)
    local pd_seen, long_pd_seen = false, false
    for _, d in ipairs(drawn_texts) do
        if d.text:find("OurAirports（PD）", 1, true) then
            pd_seen = true
        end
        if d.text:find("パブリックドメイン", 1, true) then
            long_pd_seen = true
        end
    end
    check("info PD notation", pd_seen and not long_pd_seen)
    frame.screen_id = "radar"
    write_file(airports_path, "not json {")
    frame:_load_airports()
    check("airports corrupt state",
        frame.airports_state == "corrupt"
        and frame:_airports_status_text()
            :find("破損", 1, true) ~= nil)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport corrupt not drawn",
        drawn_exact("Small Field") == nil)
    write_file(airports_path, fixture_json)
    frame:_load_airports()
    check("airports restored", frame.airports_state == "ready")
    -- 代替場所（koreader直下）からも読み、配置場所を示す。
    os.remove(airports_path)
    write_file("/tmp/adsb_smoke/airports_jp.json", fixture_json)
    frame:_load_airports()
    check("airports loaded from alternate location",
        frame.airports_state == "ready"
        and frame:_airports_status_text():find(
            "koreader直下", 1, true) ~= nil,
        frame:_airports_status_text())
    os.remove("/tmp/adsb_smoke/airports_jp.json")
    -- ファイル名の揺れ（.txt付き）も拾い、配置場所を示す。
    write_file(airports_path .. ".txt", fixture_json)
    frame:_load_airports()
    check("airports txt suffix picked up with label",
        frame.airports_state == "ready"
        and frame.airports_source_canonical == false
        and frame:_airports_status_text():find(
            ".txt付き", 1, true) ~= nil,
        frame:_airports_status_text())
    os.remove(airports_path .. ".txt")
    -- 診断記録に探索先とフォルダ内一覧が残る。
    frame:_load_airports()
    local diag_f = io.open(
        "/tmp/adsb_smoke/settings/adsbradar/airports_diag.txt",
        "rb")
    local diag_text = diag_f and diag_f:read("*a") or ""
    if diag_f then diag_f:close() end
    check("airports diag written",
        frame.airports_state == "missing"
        and diag_text:find("期待配置先", 1, true) ~= nil
        and diag_text:find("正規フォルダ内の実ファイル一覧",
            1, true) ~= nil
        and diag_text:find("結果: missing", 1, true) ~= nil,
        diag_text)
    write_file(airports_path, fixture_json)
    frame:_load_airports()
    check("airports restored canonical",
        frame.airports_state == "ready"
        and frame.airports_source_canonical == true)

    -- 地図更新の確認ダイアログに概算と差分確認が出る。
    frame:_confirm_map_update("current")
    local confirm = last_shown()
    check("map update confirm estimate", confirm ~= nil
        and confirm.text:find("概算取得量", 1, true) ~= nil
        and confirm.text:find("差分確認", 1, true) ~= nil,
        confirm and confirm.text)
    if confirm and confirm.cancel_callback then
        confirm.cancel_callback()
    end
    -- 現在の空域の地図更新と進捗の空域名表示。
    local tiles = frame:_map_update_targets("current")
    frame:_start_map_update(tiles)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local progress_profile = false
    for _, d in ipairs(drawn_texts) do
        if d.text:find("地図を更新中", 1, true)
                and d.text:find("紀美野", 1, true) then
            progress_profile = true
        end
    end
    check("map progress shows profile", progress_profile)
    run_scheduled(400)
    check("map update done phase3", frame.map_update == nil)
    frame:_ensure_background()
    run_scheduled(20)
    check("background ready phase3",
        frame.bg_state == "ready", frame.bg_state)

    -- キャッシュ統計と設定行。
    frame._cache_stats_cache = nil
    local stats = frame:_cache_stats()
    check("cache stats tiles", stats.tiles.count >= 52
        and stats.tiles.bytes > 0, stats.tiles.count)
    check("cache stats per profile",
        stats.per_profile["builtin_misato"] ~= nil
        and stats.per_profile["builtin_misato"].count >= 1)
    -- 設定トップには合計のみ。個別はキャッシュ詳細画面へ。
    check("cache settings rows",
        settings_row("キャッシュ合計") ~= nil
        and settings_row("キャッシュ合計").action ~= nil
        and settings_row("共有タイルキャッシュ") == nil
        and settings_row("背景: 紀美野") == nil
        and settings_row("空港・滑走路オーバーレイ") ~= nil
        and settings_row("アップデートを確認") ~= nil)
    local function cache_row(label_part)
        for _, row in ipairs(frame:_cache_rows()) do
            if row.label and row.label:find(label_part, 1, true) then
                return row
            end
        end
        return nil
    end
    check("cache detail rows",
        cache_row("共有タイルキャッシュ") ~= nil
        and cache_row("背景キャッシュ合計") ~= nil
        and cache_row("背景: 紀美野") ~= nil
        and cache_row("背景キャッシュを削除") ~= nil
        and cache_row("共有タイルキャッシュを削除") ~= nil
        and cache_row("キャッシュ破損検証") ~= nil)
    -- 合計行から詳細画面へ遷移し、戻れること。
    settings_row("キャッシュ合計").action()
    check("cache detail navigation",
        frame.screen_id == "cache", frame.screen_id)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("cache detail paints",
        drawn_exact("キャッシュ詳細") ~= nil
        and drawn_exact("設定へ戻る") ~= nil)
    -- 詳細画面の削除は確認付き。
    cache_row("背景キャッシュを削除").action()
    local cache_delete_confirm = last_shown()
    check("cache detail delete confirm",
        cache_delete_confirm ~= nil
        and cache_delete_confirm.text:find(
            "背景キャッシュを全て削除", 1, true) ~= nil,
        cache_delete_confirm and cache_delete_confirm.text)
    cache_delete_confirm.cancel_callback()
    frame.screen_id = "settings"
    -- 2回目の更新は全て304で、背景索引は変わらない
    -- （変更なしでは背景を無効化しない）。
    local index_path =
        "/tmp/adsb_smoke/settings/adsbradar/backgrounds/index.txt"
    local index_before = read_file(index_path)
    frame:_start_map_update(tiles)
    run_scheduled(400)
    check("map update 304 keeps backgrounds",
        frame.map_update == nil
        and read_file(index_path) == index_before)
    -- 空域別背景削除は確認付き。
    local misato = frame:_current_profile()
    frame:_confirm_delete_profile_backgrounds(misato)
    local delete_confirm = last_shown()
    check("per-profile delete confirm", delete_confirm ~= nil
        and delete_confirm.text:find("紀美野", 1, true) ~= nil,
        delete_confirm and delete_confirm.text)
    delete_confirm.ok_callback()
    frame._cache_stats_cache = nil
    local stats2 = frame:_cache_stats()
    check("per-profile backgrounds deleted",
        stats2.per_profile["builtin_misato"] == nil
        or stats2.per_profile["builtin_misato"].count == 0)
    run_scheduled(20)
    -- 容量上限：古いタイルが追い出される。
    local old_tile =
        "/tmp/adsb_smoke/settings/adsbradar/tiles/8_1_1.adst"
    write_file(old_tile,
        "ADST1\netag: -\nfetched: 1\nchecksum: 0\n\n"
        .. string.rep("x", 5000))
    frame._cache_stats_cache = nil
    local total_bytes = frame:_cache_stats().tiles.bytes
    frame.tile_cap_bytes = total_bytes - 100
    frame:_start_map_update(
        frame:_map_update_targets("current"))
    run_scheduled(400)
    check("tile cap evicts oldest",
        frame.map_update == nil
        and read_file(old_tile) == nil)
    frame.tile_cap_bytes = 100 * 1024 * 1024

    -- 自己更新：リリースなし／最新版／新版の適用。
    _G.github_release_mode = "none"
    frame:_check_update()
    run_scheduled(20)
    check("update no release", last_shown() ~= nil
        and last_shown().text:find(
            "リリースがまだない", 1, true) ~= nil,
        last_shown() and last_shown().text)
    _G.github_release_mode = "equal"
    frame:_check_update()
    run_scheduled(20)
    check("update already latest", last_shown() ~= nil
        and last_shown().text:find("最新版", 1, true) ~= nil,
        last_shown() and last_shown().text)
    -- 新版zipフィクスチャを実際に作る。
    os.execute("rm -rf /tmp/adsb_update_src /tmp/adsb_update.zip"
        .. " && mkdir -p /tmp/adsb_update_src/adsbradar.koplugin"
        .. " /tmp/adsb_smoke/plugins/custom-name.koplugin"
        .. " /tmp/adsb_smoke/plugins/adsbradar.koplugin")
    -- 標準パス側は触られてはならない（導出先だけが対象）。
    write_file("/tmp/adsb_smoke/plugins/adsbradar.koplugin/_meta.lua",
        'return { version = "0.0.0" }\n')
    write_file("/tmp/adsb_update_src/adsbradar.koplugin/main.lua",
        "-- dummy new version\n")
    write_file("/tmp/adsb_update_src/adsbradar.koplugin/_meta.lua",
        'return { version = "9.9.9" }\n')
    write_file("/tmp/adsb_smoke/plugins/custom-name.koplugin/main.lua",
        "-- dummy old version\n")
    write_file("/tmp/adsb_smoke/plugins/custom-name.koplugin/_meta.lua",
        'return { version = "0.3.0" }\n')
    -- 旧版にだけあるモジュールは更新後に消えるはずである。
    write_file(
        "/tmp/adsb_smoke/plugins/custom-name.koplugin/"
        .. "adsbradar_old.lua", "-- stale module\n")
    os.execute("cd /tmp/adsb_update_src"
        .. " && zip -qr /tmp/adsb_update.zip adsbradar.koplugin")
    _G.update_zip_bytes = read_file("/tmp/adsb_update.zip")
    _G.update_zip_size = #_G.update_zip_bytes
    local profiles_before = read_file(
        "/tmp/adsb_smoke/settings/adsbradar/profiles.json")
    _G.github_release_mode = "newer"
    frame:_check_update()
    run_scheduled(20)
    local update_confirm = last_shown()
    check("update confirm shown", update_confirm ~= nil
        and update_confirm.text:find("v9.9.9", 1, true) ~= nil
        and update_confirm.text:find("空港表示", 1, true) ~= nil,
        update_confirm and update_confirm.text)
    -- 実機（KindleのFAT）ではディレクトリのrenameが失敗し、
    -- unzipも権限警告で非ゼロ終了した。どちらでも更新が
    -- 成功することを確かめる。
    local real_rename = os.rename
    local real_execute = os.execute
    os.rename = function()
        return nil, "simulated rename failure", 13
    end
    os.execute = function(cmd)
        if cmd:find("unzip", 1, true) then
            real_execute(cmd)
            return nil, "exit", 1
        end
        return real_execute(cmd)
    end
    update_confirm.ok_callback()
    run_scheduled(20)
    os.rename = real_rename
    os.execute = real_execute
    local new_meta = read_file(
        "/tmp/adsb_smoke/plugins/custom-name.koplugin/_meta.lua")
    local backup_meta = read_file(
        "/tmp/adsb_smoke/plugins/custom-name.koplugin.bak/_meta.lua")
    check("update applied to derived dir", new_meta ~= nil
        and new_meta:find("9.9.9", 1, true) ~= nil, new_meta)
    local standard_meta = read_file(
        "/tmp/adsb_smoke/plugins/adsbradar.koplugin/_meta.lua")
    check("update leaves standard path untouched",
        standard_meta ~= nil
        and standard_meta:find("0.0.0", 1, true) ~= nil,
        standard_meta)
    check("update backup kept", backup_meta ~= nil
        and backup_meta:find("0.3.0", 1, true) ~= nil,
        backup_meta)
    check("update preserves settings",
        read_file("/tmp/adsb_smoke/settings/adsbradar/profiles.json")
            == profiles_before)
    check("update done message", last_shown() ~= nil
        and last_shown().text:find("再起動", 1, true) ~= nil,
        last_shown() and last_shown().text)
    check("update removes stale module",
        read_file("/tmp/adsb_smoke/plugins/custom-name.koplugin/"
            .. "adsbradar_old.lua") == nil
        and read_file(
            "/tmp/adsb_smoke/plugins/custom-name.koplugin.bak/"
            .. "adsbradar_old.lua") ~= nil)
    -- 上書きコピーが失敗した場合は退避から書き戻され、
    -- 現在の版がそのまま残ることを確かめる。
    write_file("/tmp/adsb_smoke/plugins/custom-name.koplugin/main.lua",
        "-- dummy old version\n")
    write_file("/tmp/adsb_smoke/plugins/custom-name.koplugin/_meta.lua",
        'return { version = "0.3.0" }\n')
    os.execute("rm -rf /tmp/adsb_smoke/plugins/"
        .. "custom-name.koplugin.bak")
    os.execute = function(cmd)
        if cmd:find("cp ", 1, true)
                and cmd:find("adsbradar_update_tmp", 1, true) then
            return nil, "exit", 1
        end
        return real_execute(cmd)
    end
    frame:_apply_update({
        tag = "v9.9.9",
        asset_url = "https://github.com/ehjivh/"
            .. "kindle-ADS-B-Radar/releases/download/v9.9.9/"
            .. "adsbradar-v9.9.9.zip",
        asset_size = _G.update_zip_size,
    })
    run_scheduled(20)
    os.execute = real_execute
    local rolled_meta = read_file(
        "/tmp/adsb_smoke/plugins/custom-name.koplugin/_meta.lua")
    check("update rollback keeps old version",
        rolled_meta ~= nil
        and rolled_meta:find("0.3.0", 1, true) ~= nil,
        rolled_meta)
    check("update rollback message", last_shown() ~= nil
        and last_shown().text:find("配置できない", 1, true)
            ~= nil
        and last_shown().text:find(
            "現在の版はそのままである", 1, true) ~= nil,
        last_shown() and last_shown().text)
    check("update rollback backup kept",
        read_file("/tmp/adsb_smoke/plugins/"
            .. "custom-name.koplugin.bak/_meta.lua") ~= nil)
    -- 入れ替え先が実在しない場合は、ダウンロード前に探した
    -- パスを示して止まる（取得も展開もしない）。
    os.remove(
        "/tmp/adsb_smoke/plugins/custom-name.koplugin/main.lua")
    _G.update_zip_downloads = 0
    frame:_apply_update({
        tag = "v9.9.9",
        asset_url = "https://github.com/ehjivh/"
            .. "kindle-ADS-B-Radar/releases/download/v9.9.9/"
            .. "adsbradar-v9.9.9.zip",
        asset_size = _G.update_zip_size,
    })
    run_scheduled(20)
    check("update missing dir errors before download",
        _G.update_zip_downloads == 0
        and last_shown() ~= nil
        and last_shown().text:find(
            "プラグインフォルダが見つからない", 1, true) ~= nil
        and last_shown().text:find(
            "/tmp/adsb_smoke/plugins/custom-name.koplugin",
            1, true) ~= nil,
        last_shown() and last_shown().text)
    _G.github_release_mode = "none"
end



-- 空港タブ：キー無しは近傍推定、キー有りはAirLabs発着表。
do
    local function write_text(path, text)
        local f = assert(io.open(path, "wb"))
        f:write(text)
        f:close()
    end
    local function text_seen(substr)
        for _, d in ipairs(drawn_texts) do
            if d.text:find(substr, 1, true) then return d end
        end
        return nil
    end
    local key_path =
        "/tmp/adsb_smoke/settings/adsbradar/airlabs_key.txt"
    os.remove(key_path)
    frame.settings:set("airport_iata", "KIX")
    frame.airport_cache = {}
    -- 近傍推定用に、KIX近傍の降下接近・上昇離脱・地上機を置く。
    -- adsb.fiモックは固定応答のため、分類結果を直接差し替えて
    -- 描画とタップを確かめ、取得経路は別途呼ぶ。
    frame:_on_tab("airport")
    check("airport tab opens", frame.screen_id == "airport")
    run_scheduled(20)
    check("airport nearby mode without key",
        frame.airport_mode == "nearby"
        and frame.airport_state == "ok",
        frame.airport_state)
    frame.airport_cache["KIX"] = {
        at = os.time(), mode = "nearby",
        nearby = {
            arr = { {
                hex = "arr001", callsign = "ANA123",
                lat = 34.43, lon = 135.30, ground = false,
                alt_ft = 3000, gs_kt = 180,
                baro_rate_fpm = -700, dist_km = 5.2,
                nearby_category = "arr",
            } },
            dep = { {
                hex = "dep001", callsign = "JAL456",
                lat = 34.40, lon = 135.20, ground = false,
                alt_ft = 6000, gs_kt = 280,
                baro_rate_fpm = 1500, dist_km = 8.0,
                nearby_category = "dep",
            } },
            ground = { {
                hex = "gnd001", registration = "JA999A",
                lat = 34.427, lon = 135.244, ground = true,
                gs_kt = 10, dist_km = 0.5,
                nearby_category = "ground",
            } },
        },
    }
    frame.airport_direction = "arr"
    drawn_texts = {}
    local nearby_bb = make_bb()
    frame:paintTo(nearby_bb, 0, 0)
    check("airport tab label drawn",
        drawn_exact("空港") ~= nil)
    check("airport nearby guidance",
        text_seen("推定表示（APIキー未設定）") ~= nil
        and text_seen("時刻表・遅延は分からない") ~= nil
        and text_seen("airlabs_key.txt") ~= nil)
    check("airport nearby arrival row",
        text_seen("ANA123") ~= nil
        and text_seen("5.2 km") ~= nil
        and text_seen("3000 ft") ~= nil
        and text_seen("180 kt") ~= nil)
    check("airport nearby row no category or vertical rate",
        text_seen("到着推定") == nil
        and text_seen("出発推定") == nil
        and text_seen("ft/min") == nil
        and text_seen("昇降率") == nil)
    -- 表のタイトル行が列名を持ち、行より上にある。
    local hdr_route = drawn_exact("経路")
    local hdr_dist = drawn_exact("距離")
    check("airport nearby table header",
        drawn_exact("便名") ~= nil
        and hdr_route ~= nil and hdr_dist ~= nil
        and drawn_exact("高度") ~= nil
        and drawn_exact("速度") ~= nil
        and hdr_route.x < hdr_dist.x
        and hdr_route.y < text_seen("ANA123").y)
    -- 注意書きは表より下にあり、下部タブ（y=1000）とは
    -- 余白を空けて重ならない。
    check("airport nearby notes at bottom",
        text_seen("推定表示（APIキー未設定）").y
            > text_seen("ANA123").y
        and text_seen("推定表示（APIキー未設定）").y > 800
        and text_seen("airlabs_key.txt").y
            > text_seen("推定表示（APIキー未設定）").y
        and text_seen("airlabs_key.txt").y + 16 <= 1000 - 20,
        text_seen("airlabs_key.txt").y)
    -- タイトル行の文字は上下の枠線・区切り線から余白を空けて
    -- 中央に置かれる（ヘッダー背景矩形から座標を確かめる）。
    local header_rect = nil
    for _, r in ipairs(nearby_bb.rect_list) do
        if r.color == 12 and r.w > 1000 and r.h >= 50 then
            header_rect = r
        end
    end
    local header_text = drawn_exact("便名")
    check("airport table header clearance",
        header_rect ~= nil and header_text ~= nil
        and header_text.y - header_rect.y >= 4
        and (header_rect.y + header_rect.h - 2)
            - (header_text.y + header_text.size) >= 4
        and text_seen("ANA123").y
            > header_rect.y + header_rect.h,
        tostring(header_rect and header_rect.y) .. "/"
            .. tostring(header_rect and header_rect.h) .. "/"
            .. tostring(header_text and header_text.y))
    -- 表に省略記号（文字化けの原因）を使わない。
    local ellipsis_found = false
    for _, d in ipairs(drawn_texts) do
        if d.text:find("…", 1, true)
                or d.text:find("...", 1, true) then
            ellipsis_found = true
        end
    end
    check("airport table no ellipsis", not ellipsis_found)
    -- 行タップで便詳細へ（追跡中機体として扱う）。
    local row_button = nil
    for _, b in ipairs(frame.buttons) do
        if b.rect.y > 200 and b.rect.h == 48
                and b.rect.w > 1000 then
            row_button = b
            break
        end
    end
    check("airport nearby row button", row_button ~= nil)
    if row_button then
        row_button.action()
        run_scheduled(20)
        check("airport nearby tap opens flight",
            frame.screen_id == "flight"
            and frame.detail_ac ~= nil
            and frame.detail_ac.hex == "arr001",
            frame.screen_id)
    end
    -- キーを配置するとAirLabs方式へ切り替わる。
    write_text(key_path, "  TESTKEY\n")
    check("airlabs key read trimmed",
        frame:_airlabs_key() == "TESTKEY")
    frame:_on_tab("airport")
    run_scheduled(20)
    check("airport airlabs mode with key",
        frame.airport_mode == "airlabs"
        and frame.airport_state == "ok"
        and _G.airlabs_requests == 2,
        tostring(frame.airport_state) .. "/"
            .. tostring(_G.airlabs_requests))
    frame.airport_direction = "arr"
    drawn_texts = {}
    local arr_bb = make_bb()
    frame:paintTo(arr_bb, 0, 0)
    check("airport airlabs arrival row",
        text_seen("JL456") ~= nil
        and text_seen("17:10->17:40") ~= nil
        and text_seen("HND 羽田") ~= nil
        and text_seen("遅延 +30分") ~= nil
        and text_seen("T1 / G9 / B2") ~= nil)
    check("airport airlabs table header",
        drawn_exact("時刻") ~= nil
        and drawn_exact("便名") ~= nil
        and drawn_exact("出発地") ~= nil
        and drawn_exact("状態") ~= nil
        and drawn_exact("T・G・手荷物") ~= nil
        and drawn_exact("時刻").y < text_seen("JL456").y)
    -- 出典・取得時刻・照会回数は「更新」ボタン左横の上部にあり、
    -- 画面下部には残らない。
    local status_line = text_seen("出典: AirLabs")
    local update_label = drawn_exact("更新")
    check("airport airlabs status near update",
        status_line ~= nil and update_label ~= nil
        and status_line.y < text_seen("JL456").y
        and status_line.x < update_label.x
        and status_line.text:find("照会", 1, true) ~= nil
        and text_seen("AirLabs発着表") == nil)
    -- 30分遅延は反転バッジ（黒地に白文字）。
    local badge_text = text_seen("遅延 +30分")
    local badge_rect = false
    for _, r in ipairs(arr_bb.rect_list) do
        if r.color == 0 and r.h >= 30 and r.h < 48
                and r.y > 200 and r.y < 300 then
            badge_rect = true
        end
    end
    check("airport delay badge inverted",
        badge_text ~= nil and badge_text.fgcolor == 15
        and badge_rect)
    -- ゲート列は黒、ゼブラストライプ（行高の薄灰塗り）は無い。
    local zebra = false
    for _, r in ipairs(arr_bb.rect_list) do
        if r.color == 12 and r.h == 48 then zebra = true end
    end
    check("airport gate black no zebra",
        text_seen("T1 / G9 / B2").fgcolor == 0
        and not zebra)
    check("airport key never drawn",
        text_seen("TESTKEY") == nil)
    -- キャッシュ内では再照会しない。
    frame:_on_tab("radar")
    frame:_on_tab("airport")
    run_scheduled(20)
    check("airport cache no requery",
        _G.airlabs_requests == 2, _G.airlabs_requests)
    -- 手動更新では再照会する。
    frame:_fetch_airport(true)
    run_scheduled(20)
    check("airport manual update requeries",
        _G.airlabs_requests == 4, _G.airlabs_requests)
    -- 出発表示と行タップ要約（追跡中機体に一致しない便）。
    frame.airport_direction = "dep"
    frame.aircraft = {}
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport airlabs departure row",
        text_seen("NH123") ~= nil
        and text_seen("19:00->19:25") ~= nil
        and text_seen("HND 羽田") ~= nil
        and text_seen("遅延 +25分") ~= nil
        and text_seen("T1 / G12") ~= nil
        and text_seen("T1 / G12").fgcolor == 0)
    check("airport airlabs departure header",
        drawn_exact("行先") ~= nil
        and drawn_exact("T・ゲート") ~= nil
        and drawn_exact("行先").y < text_seen("NH123").y)
    local dep_button = nil
    for _, b in ipairs(frame.buttons) do
        if b.rect.y > 200 and b.rect.h == 48
                and b.rect.w > 1000 then
            dep_button = b
            break
        end
    end
    if dep_button then
        dep_button.action()
        local summary = shown[#shown]
        check("airport row summary dialog",
            summary ~= nil
            and summary.text:find("NH123", 1, true) ~= nil
            and summary.text:find("予定 19:00", 1, true) ~= nil
            and summary.text:find("推定 19:25", 1, true) ~= nil,
            summary and summary.text)
    end
    -- IATA入力の検証。
    check("airport iata validation",
        frame:_select_airport("xx") == false
        and frame:_airport_iata() == "KIX")
    check("airport iata select lowercase",
        frame:_select_airport("hnd") == true
        and frame:_airport_iata() == "HND")
    run_scheduled(20)
    frame.settings:set("airport_iata", "KIX")
    -- 空港選択画面（検索付き一覧）。
    frame.screen_id = "airport"
    frame.airport_view = "select"
    frame.airport_search = nil
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport selector paints",
        text_seen("空港を選ぶ") ~= nil
        and text_seen("KIX") ~= nil)
    frame.airport_view = "list"
    -- 設定行にキー有無だけが出る（キー自体は出ない）。
    local key_row = nil
    for _, row in ipairs(frame:_settings_rows()) do
        if row.label and row.label:find("AirLabsキー", 1, true) then
            key_row = row
        end
    end
    check("settings airlabs key presence only",
        key_row ~= nil and key_row.value == "設定済み")
    local function api_row()
        for _, row in ipairs(frame:_settings_rows()) do
            if row.label and row.label:find(
                    "AirLabs API を使う", 1, true) then
                return row
            end
        end
    end
    check("settings airlabs api toggle default on",
        api_row() ~= nil and api_row().value == "ON"
        and frame:_airport_api_enabled())
    local requests_before_off = _G.airlabs_requests
    api_row().action()
    check("settings airlabs api toggle off",
        api_row().value == "OFF"
        and not frame:_airport_api_enabled())
    frame.settings:set("airport_iata", "KIX")
    frame:_on_tab("airport")
    run_scheduled(20)
    check("airport nearby when api off despite key",
        frame.airport_mode == "nearby"
        and frame.airport_state == "ok"
        and _G.airlabs_requests == requests_before_off,
        tostring(frame.airport_state) .. "/"
            .. tostring(_G.airlabs_requests))
    frame.airport_direction = "arr"
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport api off guidance wording",
        text_seen("推定表示（API利用OFF）") ~= nil
        and text_seen("APIキー未設定") == nil
        and text_seen("AirLabs API を使う") ~= nil)
    -- 下部注記は下部タブ（y=1000）の上枠線から離れている。
    local api_off_note = text_seen("発着表になる")
    local api_off_head = text_seen("推定表示（API利用OFF）")
    check("airport api off footer clears tabs",
        api_off_note ~= nil and api_off_head ~= nil
        and api_off_head.y < api_off_note.y
        and api_off_note.y + api_off_note.size <= 1000 - 24,
        api_off_note and api_off_note.y)
    api_row().action()
    check("settings airlabs api toggle back on",
        api_row().value == "ON"
        and frame:_airport_api_enabled())
    frame:_on_tab("airport")
    run_scheduled(20)
    check("airport airlabs again when api on",
        frame.airport_mode == "airlabs"
        and frame.airport_state == "ok"
        and _G.airlabs_requests == requests_before_off + 2,
        tostring(frame.airport_state) .. "/"
            .. tostring(_G.airlabs_requests))
    -- コードシェア集約：運航便JQ16へ他3便をまとめる。
    local function cs_flight(iata, cs)
        return {
            flight_iata = iata, cs_flight_iata = cs,
            codeshare = cs ~= nil and cs ~= iata,
            dep_iata = "KIX", arr_iata = "CNS",
            other_iata = "CNS", dep_terminal = "1",
            dep_gate = "6",
            dep_time = "2026-12-19 21:38",
            dep_estimated = "2026-12-19 23:11",
            delay_min = 93, status = "scheduled",
            status_ja = "予定",
            sort_key = "2026-12-19 21:38",
        }
    end
    frame.airport_cache["KIX"] = {
        at = os.time(), mode = "airlabs",
        arr = { flights = {} },
        dep = { flights = {
            cs_flight("QF1234", "JQ16"),
            cs_flight("JQ16", nil),
            cs_flight("AA5678", "JQ16"),
            cs_flight("BA9012", "JQ16"),
        } },
    }
    frame.airport_direction = "dep"
    frame.airport_page = 1
    frame.aircraft = {}
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport codeshare aggregated row",
        text_seen("JQ16 (+他3便)") ~= nil
        and text_seen("QF1234") == nil
        and text_seen("CNS ケアンズ") ~= nil
        and text_seen("21:38->23:11") ~= nil
        and text_seen("遅延 +93分") ~= nil
        and text_seen("T1 / G6") ~= nil)
    local cs_ellipsis = false
    for _, d in ipairs(drawn_texts) do
        if d.text:find("…", 1, true)
                or d.text:find("...", 1, true) then
            cs_ellipsis = true
        end
    end
    check("airport codeshare row no ellipsis",
        not cs_ellipsis)
    -- 集約行タップの要約にコードシェア便名が並ぶ。
    local agg_button = nil
    for _, b in ipairs(frame.buttons) do
        if b.rect.y > 200 and b.rect.h == 48
                and b.rect.w > 1000 then
            agg_button = b
            break
        end
    end
    if agg_button then
        agg_button.action()
        local summary = shown[#shown]
        check("airport aggregated summary lists codeshares",
            summary ~= nil
            and summary.text:find("JQ16", 1, true) ~= nil
            and summary.text:find("AA5678", 1, true) ~= nil
            and summary.text:find("QF1234", 1, true) ~= nil,
            summary and summary.text)
    end
    -- 設定で集約OFFにすると全行が(CS)付きで出る。
    local function cs_row()
        for _, row in ipairs(frame:_settings_rows()) do
            if row.label and row.label:find(
                    "コードシェア便を集約", 1, true) then
                return row
            end
        end
    end
    check("settings codeshare aggregate default on",
        cs_row() ~= nil and cs_row().value == "ON")
    cs_row().action()
    check("settings codeshare aggregate off",
        cs_row().value == "OFF"
        and not frame:_airport_codeshare_aggregate())
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport codeshare rows when aggregate off",
        text_seen("AA5678 (CS)") ~= nil
        and text_seen("QF1234 (CS)") ~= nil
        and text_seen("(+他") == nil)
    cs_row().action()
    check("settings codeshare aggregate back on",
        cs_row().value == "ON")
    -- ページ送りのタップ領域は高さ72で、下部タブと重ならない。
    local many = {}
    for i = 1, 30 do
        local f = cs_flight("NH" .. (100 + i), nil)
        f.other_iata = "HND"
        f.arr_iata = "HND"
        f.dep_time = string.format(
            "2026-12-19 %02d:%02d", 6 + math.floor(i / 6),
            (i % 6) * 10)
        f.sort_key = f.dep_time
        f.delay_min = 0
        many[#many + 1] = f
    end
    frame.airport_cache["KIX"].dep.flights = many
    frame.airport_page = 1
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local pager_button = nil
    for _, b in ipairs(frame.buttons) do
        if b.rect.h == 72 and b.rect.y > 700
                and b.rect.y < 1000 and b.rect.w == 220 then
            pager_button = b
        end
    end
    check("airport pager tap target roomy",
        pager_button ~= nil
        and pager_button.rect.y + pager_button.rect.h
            <= 1000 - 20
        and text_seen("1 / ") ~= nil,
        pager_button and pager_button.rect.y)
    -- 実効時刻順：現在−10分を基準に、直前10分以内と未来の便が
    -- 先頭、10分より前の便は末尾。設定ONでは過去便が消える。
    local function timed_flight(iata, offset_s)
        return {
            flight_iata = iata, dep_iata = "KIX",
            arr_iata = "HND", other_iata = "HND",
            dep_terminal = "1", dep_gate = "6",
            dep_time = os.date("%Y-%m-%d %H:%M",
                os.time() + offset_s),
            delay_min = 0, status = "scheduled",
            status_ja = "予定",
        }
    end
    frame.airport_cache["KIX"].dep.flights = {
        timed_flight("PAST30", -1800),
        timed_flight("FUTURE", 1800),
        timed_flight("PAST5", -300),
    }
    frame.airport_direction = "dep"
    frame.airport_page = 1
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport effective order cutoff grouping",
        text_seen("PAST5") ~= nil
        and text_seen("FUTURE") ~= nil
        and text_seen("PAST30") ~= nil
        and text_seen("PAST5").y < text_seen("FUTURE").y
        and text_seen("FUTURE").y < text_seen("PAST30").y)
    local function hide_row()
        for _, row in ipairs(frame:_settings_rows()) do
            if row.label and row.label:find(
                    "10分以上前の過去便を非表示", 1, true) then
                return row
            end
        end
    end
    check("settings hide past default off",
        hide_row() ~= nil and hide_row().value == "OFF"
        and not frame:_airport_hide_past())
    hide_row().action()
    check("settings hide past on",
        hide_row().value == "ON"
        and frame:_airport_hide_past())
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("airport past flights hidden when setting on",
        text_seen("PAST30") == nil
        and text_seen("PAST5") ~= nil
        and text_seen("FUTURE") ~= nil
        and text_seen("PAST5").y < text_seen("FUTURE").y)
    hide_row().action()
    check("settings hide past back off",
        hide_row().value == "OFF")
    os.remove(key_path)
    frame:_on_tab("radar")
end

-- 近傍推定の行経路：表示中ページ分だけを1件ずつ順に照会し、
-- 出発・到着IATAを表示する。区分と昇降率は表示しない。
do
    local function text_seen(substr)
        for _, d in ipairs(drawn_texts) do
            if d.text:find(substr, 1, true) then return d end
        end
        return nil
    end
    local function route_body(dep, arr)
        return '{"response":{"flightroute":{'
            .. '"origin":{"iata_code":"' .. dep .. '"},'
            .. '"destination":{"iata_code":"' .. arr .. '"}}}}'
    end
    local function fake_route_factory(state)
        return function(host, port)
            state.active = (state.active or 0) + 1
            state.max_active = math.max(
                state.max_active or 0, state.active)
            local conn = { sent = false, closed = false }
            function conn:connect_step() return "done" end
            function conn:handshake_step() return "done" end
            function conn:send_step(data)
                conn.cs = data:match(
                    "/v0/callsign/([%w%-]+)")
                state.requests[#state.requests + 1] = conn.cs
                state.conns[conn.cs] = conn
                return "done"
            end
            function conn:receive_step()
                if state.deliver == false then
                    return "wait"
                end
                if conn.sent then return "closed" end
                conn.sent = true
                local body = state.bodies[conn.cs]
                    or '{"response":"unknown callsign"}'
                return "data", "HTTP/1.1 200 OK\r\n"
                    .. "Content-Length: " .. #body
                    .. "\r\n\r\n" .. body
            end
            function conn:close()
                if not conn.closed then
                    conn.closed = true
                    state.active = state.active - 1
                end
            end
            return conn
        end
    end
    local function set_nearby(arr, dep)
        frame:_cancel_route_query(false)
        frame.settings:set("airport_iata", "KIX")
        frame.airport_cache["KIX"] = {
            at = os.time(), mode = "nearby",
            nearby = {
                arr = arr, dep = dep or {}, ground = {},
            },
        }
        frame.screen_id = "airport"
        frame.airport_view = "list"
        frame.airport_direction = "arr"
        frame.airport_page = 1
        frame.airport_state = "ok"
        frame.airport_mode = "nearby"
    end
    local function nearby_ac(hex, callsign, category)
        return {
            hex = hex, callsign = callsign,
            lat = 34.43, lon = 135.30, ground = false,
            alt_ft = 3000, gs_kt = 180,
            baro_rate_fpm = -700, dist_km = 5.2,
            nearby_category = category or "arr",
        }
    end

    -- 順次照会・重複とコールサイン無しの除外・経路不明。
    frame.route_cache["ANA901"] = nil
    frame.route_cache["JAL902"] = nil
    frame.route_async_broken = false
    local state = {
        requests = {}, conns = {}, deliver = true,
        bodies = { ANA901 = route_body("HND", "KIX") },
    }
    frame.route_transport_factory = fake_route_factory(state)
    local no_callsign = nearby_ac("gnd901", nil)
    no_callsign.registration = "JA111A"
    set_nearby({
        nearby_ac("arr901", "ANA901"),
        nearby_ac("arr902", "JAL902"),
        nearby_ac("arr903", "ANA901"),
        no_callsign,
    }, { nearby_ac("dep901", "ANA901", "dep") })
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("nearby route pending shown",
        text_seen("照会中") ~= nil)
    run_scheduled(100)
    check("nearby route queried page sequentially",
        #state.requests == 2
        and state.requests[1] == "ANA901"
        and state.requests[2] == "JAL902"
        and state.max_active == 1,
        table.concat(state.requests, ","))
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("nearby route iata pair shown",
        text_seen("HND → KIX") ~= nil
        and text_seen("経路不明") ~= nil
        and text_seen("—") ~= nil
        and text_seen("JA111A") ~= nil)
    check("nearby route row no category or vertical rate",
        text_seen("到着推定") == nil
        and text_seen("出発推定") == nil
        and text_seen("ft/min") == nil)
    check("nearby route unknown cached",
        frame.route_cache["JAL902"] ~= nil
        and frame.route_cache["JAL902"].route == nil)
    -- 再描画ではキャッシュで再照会しない。
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    run_scheduled(100)
    check("nearby route cache no requery",
        #state.requests == 2, #state.requests)
    -- 方向を替えても、既知のコールサインは即座に埋まる。
    frame.airport_direction = "dep"
    frame.airport_page = 1
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    run_scheduled(100)
    check("nearby route shared cache across directions",
        #state.requests == 2
        and text_seen("HND → KIX") ~= nil,
        #state.requests)

    -- ページ変更で未完了のキューを中止し、新ページ分だけ照会する。
    local many = {}
    for i = 1, 30 do
        many[i] = nearby_ac(
            string.format("pg%03d", i),
            string.format("PG%03d", i))
    end
    local page_state = {
        requests = {}, conns = {}, deliver = false,
        bodies = {},
    }
    frame.route_transport_factory =
        fake_route_factory(page_state)
    set_nearby(many)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    run_scheduled(100)
    check("nearby route page queue waiting",
        #page_state.requests == 1
        and frame.route_job ~= nil
        and frame.route_job.cs == "PG001",
        table.concat(page_state.requests, ","))
    local next_text = drawn_exact("次へ")
    check("nearby route pager present", next_text ~= nil)
    if next_text then
        frame:onTap({ pos = {
            x = next_text.x + 2, y = next_text.y + 2 } })
    end
    check("nearby route page changed",
        frame.airport_page == 2, frame.airport_page)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    run_scheduled(100)
    check("nearby route page change cancels queue",
        #page_state.requests == 2
        and page_state.requests[2] ~= "PG001"
        and page_state.conns["PG001"].closed == true
        and frame.route_job ~= nil
        and frame.route_job.cs == page_state.requests[2],
        table.concat(page_state.requests, ","))
    frame:_cancel_route_query(false)

    -- 非ブロッキング照会が使えない場合は行では照会せず「—」
    -- とし、同期照会は行タップで便詳細を開いたときだけ行う。
    frame.route_cache["SYN901"] = nil
    frame.route_async_broken = false
    frame.route_transport_factory = function() return nil end
    local sync_before = _G.adsbdb_requests
    set_nearby({ nearby_ac("syn901", "SYN901") })
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    run_scheduled(20)
    check("nearby route sync fallback does not query rows",
        _G.adsbdb_requests == sync_before
        and frame.route_async_broken == true
        and frame.route_cache["SYN901"] == nil,
        _G.adsbdb_requests)
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("nearby route sync fallback shows dash",
        text_seen("—") ~= nil
        and text_seen("経路不明") == nil
        and text_seen("照会中") == nil)
    local row_button = nil
    for _, b in ipairs(frame.buttons) do
        if b.rect.y > 200 and b.rect.h == 48
                and b.rect.w > 1000 then
            row_button = b
            break
        end
    end
    check("nearby route sync fallback row button",
        row_button ~= nil)
    if row_button then
        row_button.action()
        run_scheduled(20)
        check("nearby route sync query on tap only",
            frame.screen_id == "flight"
            and _G.adsbdb_requests == sync_before + 1,
            _G.adsbdb_requests)
    end
    frame.route_transport_factory = nil
    frame.route_async_broken = false
    frame:_on_tab("radar")
end

-- ダークモード：設定行で切り替え、全画面の地と文字が反転し、
-- 背景スパンは階調の読み替えで描かれる。戻すと復元する。
do
    local function dark_row_action()
        for _, row in ipairs(frame:_settings_rows()) do
            if row.label and row.label:find("ダークモード", 1, true) then
                return row.action
            end
        end
    end
    check("dark mode row exists", dark_row_action() ~= nil)
    dark_row_action()()
    check("dark mode setting persisted",
        frame.settings:get("dark_mode") == true)
    -- 背景スパンを用意してレーダーを描く。
    frame.bg = { key = "dark-test", size = 200, spans = {
        { x = 0, y = 0, w = 50, g = 4 },   -- 海岸線
        { x = 0, y = 2, w = 50, g = 12 },  -- 水域の塗り
    } }
    frame.bg_state = "ready"
    frame.screen_id = "radar"
    drawn_texts = {}
    local dark_bb = make_bb()
    frame:paintTo(dark_bb, 0, 0)
    check("dark radar background black",
        dark_bb.rect_list[1].color == 0,
        dark_bb.rect_list[1].color)
    local has_white_text, has_update, has_old = false, false, false
    for _, d in ipairs(drawn_texts) do
        if d.fgcolor == 15 then has_white_text = true end
        if d.text == "更新" then has_update = true end
        if d.text == "今すぐ取得" then has_old = true end
    end
    check("dark radar text white", has_white_text)
    -- ダークモードの機体ラベルは白文字・黒縁取りであり、
    -- 衝突時は引き出し線付きでオフセットする。
    frame.aircraft = {
        { hex = "aaa111", callsign = "AAA111", lat = 35.0,
          lon = 139.0, x_km = 10, y_km = 10, alt_ft = 5000,
          gs_kt = 250, dist_km = 14, freshness = "fresh",
          ground = false, track_deg = 90 },
        { hex = "bbb222", callsign = "BBB222", lat = 35.0,
          lon = 139.0, x_km = 10.6, y_km = 10, alt_ft = 6000,
          gs_kt = 260, dist_km = 15, freshness = "fresh",
          ground = false, track_deg = 90 },
    }
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    local dark_leader, dark_halo, dark_label = false, false, false
    for _, rect in pairs(frame.label_rects or {}) do
        if rect.leader then dark_leader = true end
    end
    for _, d in ipairs(drawn_texts) do
        if d.text == "AAA111" and d.fgcolor == 0 then
            dark_halo = true
        end
        if d.text == "AAA111" and d.fgcolor == 15 then
            dark_label = true
        end
    end
    check("dark label halo and leader",
        dark_leader and dark_halo and dark_label)
    check("fetch button renamed to update",
        has_update and not has_old)
    local coast_white, water_dark = false, false
    for _, r in ipairs(dark_bb.rect_list) do
        if r.w == 50 and r.h == 1 and r.color == 15 then
            coast_white = true
        end
        if r.w == 50 and r.h == 1 and r.color == 4 then
            water_dark = true
        end
    end
    check("dark map spans remapped", coast_white and water_dark)
    frame.screen_id = "airport"
    frame.airport_view = "list"
    drawn_texts = {}
    local dark_airport_bb = make_bb()
    frame:paintTo(dark_airport_bb, 0, 0)
    check("dark airport background black",
        dark_airport_bb.rect_list[1].color == 0)
    local dark_airport_white = false
    for _, d in ipairs(drawn_texts) do
        if d.fgcolor == 15
                and d.text:find("空港発着", 1, true) then
            dark_airport_white = true
        end
    end
    check("dark airport text white", dark_airport_white)
    local dark_header_white, dark_header_bg = false, false
    for _, d in ipairs(drawn_texts) do
        if d.text == "便名" and d.fgcolor == 15 then
            dark_header_white = true
        end
    end
    for _, r in ipairs(dark_airport_bb.rect_list) do
        if r.h == 54 and r.w > 1000 and r.color == 4 then
            dark_header_bg = true
        end
    end
    check("dark airport table header inverted",
        dark_header_white and dark_header_bg)
    -- ダークモードの遅延バッジは白地に黒文字へ反転する。
    frame.airport_cache["KIX"] = {
        at = os.time(), mode = "airlabs",
        arr = { flights = {} },
        dep = { flights = { {
            flight_iata = "JQ16", dep_iata = "KIX",
            arr_iata = "CNS", other_iata = "CNS",
            dep_terminal = "1", dep_gate = "6",
            dep_time = "2026-12-19 21:38",
            dep_estimated = "2026-12-19 23:11",
            delay_min = 93, status = "scheduled",
            status_ja = "予定",
            sort_key = "2026-12-19 21:38",
        } } },
    }
    do
        frame.airport_direction = "dep"
        frame.airport_page = 1
        drawn_texts = {}
        local dark_badge_bb = make_bb()
        frame:paintTo(dark_badge_bb, 0, 0)
        local dark_badge_text, dark_badge_rect = false, false
        for _, d in ipairs(drawn_texts) do
            if d.text == "遅延 +93分" and d.fgcolor == 0 then
                dark_badge_text = true
            end
        end
        for _, r in ipairs(dark_badge_bb.rect_list) do
            if r.color == 15 and r.h >= 30 and r.h < 48
                    and r.y > 200 and r.y < 400 then
                dark_badge_rect = true
            end
        end
        check("dark airport delay badge inverted",
            dark_badge_text and dark_badge_rect)
    end
    -- 便詳細もダークモードで反転する（地は黒、ラベルは薄い灰
    -- #CCC=204、値は白）。
    frame.screen_id = "flight"
    drawn_texts = {}
    local dark_flight_bb = make_bb()
    frame:paintTo(dark_flight_bb, 0, 0)
    local dark_label, dark_value, dark_stats = false, false, false
    for _, d in ipairs(drawn_texts) do
        if d.text == "位置" and d.fgcolor == 204 then
            dark_label = true
        end
        if d.text:find("便詳細：", 1, true)
                and d.fgcolor == 15 then
            dark_value = true
        end
        if d.text:find("最高", 1, true)
                and d.fgcolor == 204 then
            dark_stats = true
        end
    end
    check("dark flight inverted",
        dark_flight_bb.rect_list[1].color == 0
        and dark_label and dark_value and dark_stats)
    frame.screen_id = "settings"
    drawn_texts = {}
    local dark_settings_bb = make_bb()
    frame:paintTo(dark_settings_bb, 0, 0)
    check("dark settings background black",
        dark_settings_bb.rect_list[1].color == 0)
    -- 戻すとライトへ復元する。
    dark_row_action()()
    check("dark mode off persisted",
        frame.settings:get("dark_mode") == false)
    frame.screen_id = "radar"
    local light_bb = make_bb()
    frame:paintTo(light_bb, 0, 0)
    check("light restored background white",
        light_bb.rect_list[1].color == 15,
        light_bb.rect_list[1].color)
    frame.bg = nil
    frame.bg_state = "none"
end


--------------------------------------------------------------------------
-- 無印Kindle第7世代（800x600・167ppi）軽量モード（v1.2.6）
-- PW3で閉じてから画面を差し替え、再起動相当で開き直す。
-- 全画面が800x600へ収まり（文字・ボタンとも画面外へ出ない）、
-- 軽量モードが自動ONになり、設定タップで循環することを見る。
--------------------------------------------------------------------------

do
    frame:close()
    screen_w, screen_h, screen_dpi = 800, 600, 167
    device_model = "Kindle Basic"
    plugin:open_frame()
    frame = plugin.frame
    run_scheduled(20)
    check("basic frame opened", frame ~= nil and not frame.closed)
    check("basic light auto on",
        frame:_light_setting() == "auto"
        and frame:_light_mode() == true
        and frame:_layout().light == true)
    check("basic dpi and font factor",
        frame:_layout().dpi == 167
        and math.abs(frame:_layout().font_factor
            - 300 / 167) < 0.001,
        frame:_layout().font_factor)
    check("basic history cap 120",
        frame.history.max_points == 120, frame.history.max_points)
    local bg_key = frame:_bg_key()
    check("basic background key has light mark",
        bg_key:sub(-2) == "|L", bg_key)
    check("basic background ready light",
        frame.bg_state == "ready" and frame.bg ~= nil
        and frame.bg.key:sub(-2) == "|L",
        frame.bg_state)
    -- 取得間隔の下限（設定20秒でも常時給電30秒・電池60秒）。
    frame.settings:set("interval_mains", 20)
    frame.settings:set("interval_battery", 20)
    frame.settings:set("power_mode", "mains")
    check("basic polling floor mains", frame:_interval() == 30,
        frame:_interval())
    frame.settings:set("power_mode", "battery")
    check("basic polling floor battery", frame:_interval() == 60,
        frame:_interval())
    frame.settings:set("power_mode", "auto")
    frame.settings:set("interval_battery", 60)
    -- 手動更新は下限に妨げられない。
    scheduled = {}
    local fetch_before = _G.adsbfi_requests or 0
    frame:_fetch_now()
    run_scheduled(1)
    check("basic manual update still fetches",
        (_G.adsbfi_requests or 0) > fetch_before
        and frame.fetch_state == "ok",
        tostring(fetch_before) .. "->"
            .. tostring(_G.adsbfi_requests) .. " "
            .. tostring(frame.fetch_state) .. " "
            .. tostring(frame.fetch_error))

    local function pixel_w(d)
        return math.floor(#d.text * d.size * 0.4 * 167 / 300)
    end
    local function pixel_h(d)
        return math.max(1, math.floor(d.size * 167 / 300 + 0.5))
    end
    local function paint_fit(name)
        drawn_texts = {}
        local fit_bb = make_bb()
        frame:paintTo(fit_bb, 0, 0)
        local ok_fit, detail = true, nil
        for _, d in ipairs(drawn_texts) do
            if d.x < -2 or d.y < -2
                    or d.x + pixel_w(d) > 802
                    or d.y + pixel_h(d) > 602 then
                ok_fit = false
                detail = string.format("%s at %d,%d w%d h%d",
                    d.text, d.x, d.y, pixel_w(d), pixel_h(d))
                break
            end
        end
        if ok_fit then
            for _, b in ipairs(frame.buttons) do
                local r = b.rect
                if r.x < 0 or r.y < 0 or r.x + r.w > 800
                        or r.y + r.h > 600 then
                    ok_fit = false
                    detail = string.format("button %d,%d %dx%d",
                        r.x, r.y, r.w, r.h)
                    break
                end
            end
        end
        check(name, ok_fit, detail)
        return fit_bb
    end
    local function seen(text)
        for _, d in ipairs(drawn_texts) do
            if d.text == text then return d end
        end
        return nil
    end

    -- レーダー：ラベルは軽量上限10件まで。
    frame.screen_id = "radar"
    frame.selected_hex = nil
    frame.range_km = 50
    local many = {}
    for i = 1, 15 do
        many[i] = {
            hex = string.format("lt%03d", i),
            callsign = "LIGHT" .. i,
            lat = 34.3, lon = 135.3, ground = false,
            alt_ft = 10000 + i * 100, gs_kt = 300,
            track_deg = 90, dist_km = 5 + i,
            x_km = -32 + (i - 1) % 5 * 16,
            y_km = 24 - math.floor((i - 1) / 5) * 24,
            freshness = "fresh",
        }
    end
    frame.aircraft = many
    paint_fit("basic radar fits 800x600")
    local label_count = 0
    for _ in pairs(frame.label_rects or {}) do
        label_count = label_count + 1
    end
    check("basic label cap 10", label_count <= 10
        and label_count >= 5, label_count)
    check("basic radar credit drawn",
        seen("航空機: adsb.fi Open Data") ~= nil)

    -- 便詳細。
    frame.detail_ac = many[1]
    frame.detail_seen_at = os.time()
    frame.selected_hex = many[1].hex
    for i = 1, 5 do
        frame.history:append(many[1].hex, {
            t = os.time() - 100 + i * 20,
            alt_ft = 9000 + i * 200, gs_kt = 300,
            lat = 34.3, lon = 135.3,
        })
    end
    frame.route_state = {
        status = "done",
        route = {
            airline = "Test Air",
            origin = { iata_code = "HND",
                municipality = "Tokyo" },
            destination = { iata_code = "KIX",
                municipality = "Izumisano" },
        },
    }
    frame.screen_id = "flight"
    paint_fit("basic flight fits 800x600")
    check("basic flight fields",
        seen("高度履歴") ~= nil and seen("推定経路（adsbdb）") ~= nil)

    -- 空港タブ（近傍推定）。行経路照会は軽量ペース（0.3秒）で
    -- 1件ずつ進み、機能自体は止まらない。
    local route_requests = {}
    frame.route_transport_factory = function(host, port)
        local conn = { sent = false }
        function conn:connect_step() return "done" end
        function conn:handshake_step() return "done" end
        function conn:send_step(data)
            conn.cs = data:match("/v0/callsign/([%w%-]+)")
            route_requests[#route_requests + 1] = conn.cs
            return "done"
        end
        function conn:receive_step()
            if conn.sent then return "closed" end
            conn.sent = true
            local body = '{"response":{"flightroute":{'
                .. '"origin":{"iata_code":"HND"},'
                .. '"destination":{"iata_code":"KIX"}}}}'
            return "data", "HTTP/1.1 200 OK\r\n"
                .. "Content-Length: " .. #body
                .. "\r\n\r\n" .. body
        end
        function conn:close() end
        return conn
    end
    frame.route_cache["ANA901"] = nil
    frame.route_cache["JAL902"] = nil
    frame.route_async_broken = false
    frame.nearby_route_sig = nil
    frame.settings:set("airport_iata", "KIX")
    local function nearby_ac(hex, callsign)
        return {
            hex = hex, callsign = callsign,
            lat = 34.43, lon = 135.30, ground = false,
            alt_ft = 3000, gs_kt = 180, baro_rate_fpm = -700,
            dist_km = 5.2, nearby_category = "arr",
        }
    end
    frame.airport_cache["KIX"] = {
        at = os.time(), mode = "nearby",
        nearby = {
            arr = { nearby_ac("arr901", "ANA901"),
                nearby_ac("arr902", "JAL902") },
            dep = {}, ground = {},
        },
    }
    frame.screen_id = "airport"
    frame.airport_view = "list"
    frame.airport_direction = "arr"
    frame.airport_page = 1
    frame.airport_state = "ok"
    frame.airport_mode = "nearby"
    scheduled_delays = {}
    paint_fit("basic airport fits 800x600")
    run_scheduled(100)
    local pace_seen = false
    for _, delay in ipairs(scheduled_delays) do
        if delay == 0.3 then pace_seen = true end
    end
    check("basic nearby route pace slowed",
        pace_seen and #route_requests == 2
        and route_requests[1] == "ANA901"
        and route_requests[2] == "JAL902",
        table.concat(route_requests, ","))
    paint_fit("basic airport route filled fits")
    check("basic airport route shown",
        seen("HND → KIX") ~= nil)
    frame.airport_view = "select"
    paint_fit("basic airport select fits 800x600")
    frame.airport_view = "list"

    -- 空域セレクタとプロファイル一覧。
    frame.screen_id = "selector"
    paint_fit("basic selector fits 800x600")
    frame.screen_id = "profiles"
    paint_fit("basic profiles fits 800x600")

    -- 設定3ページ。文字のポイント数はPW3相当へ戻る
    -- （名目19→約18pt。ピクセルでは約10pxで画面比に合う）。
    frame.settings:set("max_labels", 20)
    frame.screen_id = "settings"
    frame.settings_page = 1
    paint_fit("basic settings page1 fits 800x600")
    check("basic settings label cap shown",
        seen("20（軽量10）") ~= nil)
    frame.settings_page = 2
    paint_fit("basic settings page2 fits 800x600")
    local light_label = seen("　軽量モード")
    check("basic settings light row auto on",
        light_label ~= nil
        and seen("自動（現在ON）") ~= nil
        and seen("20秒（軽量30秒）") ~= nil)
    check("basic settings font physical size",
        light_label ~= nil and light_label.size >= 17
        and light_label.size <= 19,
        light_label and light_label.size)
    frame.settings_page = 3
    paint_fit("basic settings page3 fits 800x600")

    -- キャッシュ詳細。
    frame.screen_id = "cache"
    frame.cache_page = 1
    paint_fit("basic cache fits 800x600")
    frame.cache_page = 2
    paint_fit("basic cache page2 fits 800x600")

    -- 出典・利用条件（クレジット）と端末情報。
    frame.screen_id = "info"
    frame._device_info_cache = nil
    for page = 1, 3 do
        frame.info_page = page
        paint_fit("basic info page" .. page .. " fits 800x600")
    end
    frame.info_page = 1
    paint_fit("basic info device panel fits")
    check("basic device info light state",
        seen("軽量モード") ~= nil and seen("自動ON") ~= nil
        and seen("800x600・167ppi") ~= nil)

    -- 設定タップで 自動→ON→OFF→自動 と循環し、保存される。
    local function tap_light_row()
        frame.screen_id = "settings"
        frame.settings_page = 2
        drawn_texts = {}
        frame:paintTo(make_bb(), 0, 0)
        local label = seen("　軽量モード")
        assert(label, "light row not drawn")
        frame:onTap({ pos = { x = label.x + 2,
            y = label.y + 2 } })
        scheduled = {}
    end
    tap_light_row()
    check("basic light tap to manual on",
        frame:_light_setting() == "on"
        and settings_store.light_mode == "on"
        and frame:_light_mode() == true)
    frame.screen_id = "settings"
    frame.settings_page = 2
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("basic settings light row manual on",
        seen("ON") ~= nil and seen("自動（現在ON）") == nil)
    tap_light_row()
    check("basic light tap to manual off",
        frame:_light_setting() == "off"
        and settings_store.light_mode == "off"
        and frame:_light_mode() == false
        and frame:_interval() == 20
        and frame.history.max_points == 240)
    local off_key = frame:_bg_key()
    check("basic background key full when off",
        off_key:sub(-2) ~= "|L", off_key)
    frame._device_info_cache = nil
    frame.screen_id = "info"
    frame.info_page = 1
    drawn_texts = {}
    frame:paintTo(make_bb(), 0, 0)
    check("basic device info manual off",
        seen("手動OFF") ~= nil)
    tap_light_row()
    check("basic light tap back to auto",
        frame:_light_setting() == "auto"
        and settings_store.light_mode == "auto"
        and frame:_light_mode() == true
        and frame.history.max_points == 120)
    frame.screen_id = "radar"
end

-- 閉じるは確認画面を挟み、キャンセルで留まる。
frame:_on_tab("close")
local close_confirm = shown[#shown]
check("close confirmation shown", close_confirm ~= nil
    and close_confirm.text:find("プラグインを閉じる", 1, true)
        ~= nil and not frame.closed,
    close_confirm and close_confirm.text)
close_confirm.cancel_callback()
check("close cancelled stays", not frame.closed)
frame:_on_tab("close")
shown[#shown].ok_callback()
-- 閉じると回転が復元され、タイマーが止まる。
check("frame closed", frame.closed)
check("rotation restored", Screen._rot == 0, Screen._rot)

print(string.format("smoke passed %d, failed %d", passed, failed))
if failed > 0 then os.exit(1) end
