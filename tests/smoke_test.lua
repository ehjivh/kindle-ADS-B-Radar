-- Smoke test: load main.lua against stubbed KOReader modules and
-- drive the frame through its screens, fetch, and map update.
-- Run via tests/run_smoke.py. Not a substitute for device testing.

package.path = "adsbradar.koplugin/?.lua;" .. package.path

local scheduled = {}
local shown = {}

local function make_bb()
    local bb = { rects = 0 }
    function bb:paintRect(x, y, w, h, color)
        self.rects = self.rects + 1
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
        -- rough: 0.55 * size per byte (overestimates Japanese)
        return {
            w = math.floor(#self.text * self.face.size * 0.4),
            h = self.face.size,
        }
    end
    function TW:paintTo(bb, x, y) end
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

-- json via the plugin's own codec
local Profiles = require("adsbradar_profiles")
package.preload["json"] = function()
    return { decode = function(text)
        local v, err = Profiles.json_decode(text)
        if v == nil then error(err) end
        return v
    end }
end

-- Network stubs: adsb.fi JSON and GSI tile bytes.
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
            if req.url:find("adsb.fi", 1, true) then
                body = '{"ac":['
                    .. '{"hex":"abc123","flight":"TEST1",'
                    .. '"lat":34.30,"lon":135.40,"alt_baro":20000,'
                    .. '"gs":400,"track":90,"seen_pos":1},'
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

-- Tap first aircraft symbol position to select.
local item = frame.radar_items and frame.radar_items[1]
check("radar items", item ~= nil)
if item then
    frame:onTap({ pos = { x = item.x, y = item.y } })
    check("aircraft selected", frame.selected_hex ~= nil)
end

-- Range switch.
frame:_set_range(30)
run_scheduled(20)
check("range switch fetch", frame.range_km == 30
    and frame.fetch_state == "ok")

-- Selector / profiles / settings / info paint.
for _, screen in ipairs(
        { "selector", "profiles", "settings", "info", "radar" }) do
    frame.screen_id = screen
    local b = make_bb()
    frame:paintTo(b, 0, 0)
    check("paint " .. screen, b.rects > 5, b.rects)
end

-- Profile add/edit/delete via direct state calls.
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

-- Map update for current profile (all tiles return fixture).
if tile_bytes then
    frame.screen_id = "settings"
    local tiles = frame:_map_update_targets("current")
    check("map targets", #tiles == 52, #tiles)
    frame:_start_map_update(tiles)
    run_scheduled(300)
    check("map update done", frame.map_update == nil)
    check("notice set", frame.notice ~= nil, frame.notice)
    frame.screen_id = "radar"
    frame:_ensure_background()
    run_scheduled(20)
    check("background ready after update",
        frame.bg_state == "ready", frame.bg_state)
    local b = make_bb()
    frame:paintTo(b, 0, 0)
    check("radar paints with background", b.rects > 100, b.rects)
    -- Second update: ETag 304 path.
    frame:_start_map_update(tiles)
    run_scheduled(300)
    check("map update 304 done", frame.map_update == nil)
    frame:_verify_tile_cache()
    check("verify notice",
        frame.notice:find("正常", 1, true) ~= nil, frame.notice)
else
    print("SKIP: no fixture tile for map update smoke")
end

-- Close restores rotation and stops timers.
frame:close()
check("frame closed", frame.closed)
check("rotation restored", Screen._rot == 0, Screen._rot)

print(string.format("smoke passed %d, failed %d", passed, failed))
if failed > 0 then os.exit(1) end
