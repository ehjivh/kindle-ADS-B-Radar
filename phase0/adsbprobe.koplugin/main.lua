--[[--
ADS-B Radar Phase 0 probe (device side).

Runs MVT decode + extraction + simplification benchmarks on bundled
sample GSI tiles, measures line drawing into an offscreen
Blitbuffer, writes the result to koreader/settings/adsbprobe/
result.txt and shows a summary. No network access.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local Bench = require("bench")
local MVT = require("mvt")

local SAMPLES = {
    { file = "samples/8_224_101.pbf", tol = 13 },
    { file = "samples/10_897_407.pbf", tol = 10 },
    { file = "samples/11_1793_816.pbf", tol = 5 },
}

local function plugin_dir()
    local source = debug.getinfo(1, "S").source
    if source:sub(1, 1) == "@" then source = source:sub(2) end
    return source:match("^(.*)/[^/]*$") or "."
end

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

-- Draw all kept paths of one tile into an offscreen buffer, scaled
-- from extent coordinates to 1000x1000. Returns seconds, segments,
-- and which drawing primitive was available.
local function draw_bench(data)
    local layers = MVT.decode(data, {
        WA = true, AdmBdry = true, RdCL = true, RailCL = true,
    })
    local ok, bb = pcall(Blitbuffer.new, 1000, 1000,
        Blitbuffer.TYPE_BB8)
    if not ok or not bb then
        return nil, 0, "no offscreen blitbuffer"
    end
    -- Accessing a missing member of the FFI struct throws, so probe
    -- with pcall (confirmed on device 2026-12-19: no paintLine).
    local ok_line, paint_line = pcall(function() return bb.paintLine end)
    local has_paint_line = ok_line and type(paint_line) == "function"
    local black = Blitbuffer.COLOR_BLACK
    local segments = 0
    local t0 = os.clock()
    for _, layer in pairs(layers) do
        local scale = 1000 / layer.extent
        for _, f in ipairs(layer.features) do
            if f.paths then
                for _, p in ipairs(f.paths) do
                    local pts = p.pts
                    for i = 1, #pts - 3, 2 do
                        local x1 = math.floor(pts[i] * scale)
                        local y1 = math.floor(pts[i + 1] * scale)
                        local x2 = math.floor(pts[i + 2] * scale)
                        local y2 = math.floor(pts[i + 3] * scale)
                        if has_paint_line then
                            paint_line(bb, x1, y1, x2, y2, 1, black)
                        else
                            -- Bresenham with 2x2 rects
                            local dx = math.abs(x2 - x1)
                            local dy = -math.abs(y2 - y1)
                            local sx = x1 < x2 and 1 or -1
                            local sy = y1 < y2 and 1 or -1
                            local err = dx + dy
                            local x, y = x1, y1
                            while true do
                                bb:paintRect(x, y, 2, 2, black)
                                if x == x2 and y == y2 then break end
                                local e2 = 2 * err
                                if e2 >= dy then
                                    err = err + dy; x = x + sx
                                end
                                if e2 <= dx then
                                    err = err + dx; y = y + sy
                                end
                            end
                        end
                        segments = segments + 1
                    end
                end
            end
        end
    end
    local elapsed = os.clock() - t0
    if bb.free then pcall(function() bb:free() end) end
    return elapsed, segments,
        has_paint_line and "paintLine" or "bresenham paintRect"
end

local function run_probe()
    local dir = plugin_dir()
    local lines = {
        "adsbprobe Phase 0 result",
        "date: " .. os.date("%Y-%m-%d %H:%M:%S"),
        "lua: " .. tostring(_VERSION)
            .. " jit: " .. tostring(jit and jit.version),
    }
    for _, sample in ipairs(SAMPLES) do
        local data = read_file(dir .. "/" .. sample.file)
        if not data then
            lines[#lines + 1] = sample.file .. ": NOT FOUND"
        else
            local best = nil
            for _ = 1, 3 do
                local s = Bench.run_one(data, sample.tol)
                if not best or s.decode_s < best.decode_s then
                    best = s
                end
            end
            local draw_s, segments, primitive = draw_bench(data)
            lines[#lines + 1] = string.format(
                "%s bytes=%d decode=%.0fms extract+simplify=%.0fms "
                .. "mem=%.0fKB features=%d->%d points=%d->%d->%d "
                .. "draw=%s segments=%d primitive=%s layers=%s",
                sample.file, best.bytes,
                best.decode_s * 1000,
                best.extract_simplify_s * 1000,
                best.mem_kb,
                best.features, best.kept_features,
                best.points, best.kept_points,
                best.simplified_points,
                draw_s and string.format("%.0fms", draw_s * 1000)
                    or "n/a",
                segments, primitive, best.present)
        end
    end
    local text = table.concat(lines, "\n") .. "\n"
    local out_dir = DataStorage:getFullDataDir()
        .. "/settings/adsbprobe"
    os.execute("mkdir -p '" .. out_dir:gsub("'", "'\\''") .. "'")
    local f = io.open(out_dir .. "/result.txt", "w")
    if f then
        f:write(text)
        f:close()
    end
    UIManager:show(InfoMessage:new{
        text = text .. "\n保存先: settings/adsbprobe/result.txt",
    })
end

local Probe = WidgetContainer:extend{
    name = "adsbprobe",
}

function Probe:init()
    self.ui.menu:registerToMainMenu(self)
end

function Probe:addToMainMenu(menu_items)
    menu_items.adsbprobe = {
        text = _("ADS-B Radar Phase 0 Probe"),
        sorting_hint = "more_tools",
        callback = function()
            local ok, err = pcall(run_probe)
            if not ok then
                UIManager:show(InfoMessage:new{
                    text = "probe failed: " .. tostring(err),
                })
            end
        end,
    }
end

return Probe
