-- スモークテスト：スタブ化したKOReaderモジュールに対してmain.luaを読み込み、
-- フレームの各画面、取得、地図更新を通して動かす。
-- tests/run_smoke.py経由で実行する。実機テストの代替ではない。

package.path = "adsbradar.koplugin/?.lua;" .. package.path

local scheduled = {}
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
    new = function(w, h, t) return make_bb() end,
}
package.preload["ffi/blitbuffer"] = function() return Blitbuffer end

local Screen = {
    DEVICE_ROTATED_CLOCKWISE = 1,
    DEVICE_ROTATED_COUNTER_CLOCKWISE = 2,
    _rot = 0,
}
function Screen:getWidth() return 1448 end
function Screen:getHeight() return 1072 end
function Screen:getRotationMode() return self._rot end
function Screen:setRotationMode(m) self._rot = m end

local Device = { screen = Screen }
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
        return { size = size } end }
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
        -- 概算：1バイトあたり0.55×サイズ（日本語を過大評価する）
        return {
            w = math.floor(#self.text * self.face.size * 0.4),
            h = self.face.size,
        }
    end
    function TW:paintTo(bb, x, y)
        drawn_texts[#drawn_texts + 1] = {
            text = self.text, size = self.face.size, x = x, y = y,
            fgcolor = self.fgcolor,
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
            if req.url:find("adsbdb.com", 1, true) then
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

local AdsBRadar = dofile("adsbradar.koplugin/main.lua")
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
    frame:onTap({ pos = { x = item.x, y = item.y } })
    check("aircraft selected", frame.selected_hex ~= nil)
    -- タップで便詳細画面へ遷移し、推定経路を1回だけ照会する。
    check("tap opens flight detail",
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
    check("flight route labeled",
        flight_text("推定経路（adsbdb）") ~= nil
        and flight_text("出発：RJTT") ~= nil
        and flight_text("到着：RJBB") ~= nil)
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
-- ラベル矩形の高さは行間15×3行＋4＝49であり、その高さの
-- 白矩形が無いこと、白文字の縁取りが描かれていることで確かめる。
local label_white_rect = 0
for _, r in ipairs(radar_bb.rect_list) do
    if r.color == 15 and r.h == 49 and r.w < 300 then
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
-- 行間が詰まっていること（文字サイズ15の1.1倍以内）。
check("label line spacing tight",
    label_ys["TEST1"] ~= nil and label_ys["5000ft"] ~= nil
    and label_ys["5000ft"] - label_ys["TEST1"] <= 16,
    label_ys["5000ft"] and label_ys["TEST1"]
        and (label_ys["5000ft"] - label_ys["TEST1"]))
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
-- 設定：情報セクションが新しいページから始まること。
frame.screen_id = "settings"
frame.settings_page = 1
drawn_texts = {}
frame:paintTo(make_bb(), 0, 0)
check("info not on settings page 1",
    drawn_exact("情報") == nil)
frame.settings_page = 99
drawn_texts = {}
frame:paintTo(make_bb(), 0, 0)
check("info on last settings page",
    drawn_exact("情報") ~= nil
    and drawn_exact("　バージョン・出典・利用条件") ~= nil)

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

-- 閉じると回転が復元され、タイマーが止まる。
frame:close()
check("frame closed", frame.closed)
check("rotation restored", Screen._rot == 0, Screen._rot)

print(string.format("smoke passed %d, failed %d", passed, failed))
if failed > 0 then os.exit(1) end
