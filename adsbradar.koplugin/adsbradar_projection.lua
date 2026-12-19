--[[--
adsbradar用の純粋な幾何補助：空域プロファイルを中心とする
方位等距離投影、タイル列挙、折れ線の
簡略化。KOReaderへの依存はなく、ホスト側でテスト可能である。

本プラグインのモジュール名にadsbradar_接頭辞を付けるのは、
package.loadedがプラグイン間で共有されるためである（単なる"profiles"や
"projection"では他プラグインのモジュールと衝突しうる）。
--]]--

local Projection = {}

local R_EARTH_KM = 6371.0
local rad = math.rad
local deg = math.deg
-- LuaJIT（実機）にはmath.atan2があり、Lua 5.3以降（ホスト）では
-- 2引数のmath.atanへ統合された。
local atan2 = math.atan2 or math.atan

Projection.RANGES_KM = { 10, 30, 50, 100, 200 }

-- レンジからズームへの対応、1対1で固定（仕様書4.3）。
local ZOOM_FOR_RANGE = { [10] = 11, [30] = 10, [50] = 10,
    [100] = 9, [200] = 8 }

function Projection.zoom_for_range(range_km)
    return ZOOM_FOR_RANGE[range_km]
end

-- タイルのextent単位（extent 4096）でのDouglas-Peucker許容誤差。
-- 各ズームでおおむね画面1ピクセル相当（Phase 0の計測値）。
local TOL_FOR_ZOOM = { [8] = 13, [9] = 13, [10] = 10, [11] = 5 }

function Projection.tolerance_for_zoom(z)
    return TOL_FOR_ZOOM[z] or 10
end

function Projection.is_valid_range(range_km)
    return ZOOM_FOR_RANGE[range_km] ~= nil
end

-- 方位等距離投影の順変換。
-- 中心に対するx_km（東）とy_km（北）を返す。
-- 原点からの距離と方位は球面上で正確であり、
-- 距離リングと方位目盛りが意味するものと一致する。
function Projection.forward(clat, clon, lat, lon)
    local phi0, phi = rad(clat), rad(lat)
    local dlambda = rad(lon - clon)
    local cos_c = math.sin(phi0) * math.sin(phi)
        + math.cos(phi0) * math.cos(phi) * math.cos(dlambda)
    if cos_c > 1 then cos_c = 1 elseif cos_c < -1 then cos_c = -1 end
    local c = math.acos(cos_c)
    if c < 1e-12 then
        return 0, 0
    end
    local k = c / math.sin(c)
    local x = R_EARTH_KM * k * math.cos(phi) * math.sin(dlambda)
    local y = R_EARTH_KM * k * (math.cos(phi0) * math.sin(phi)
        - math.sin(phi0) * math.cos(phi) * math.cos(dlambda))
    return x, y
end

-- 大円距離（km）と初期方位（度、0=北）。
function Projection.distance_bearing(clat, clon, lat, lon)
    local phi0, phi = rad(clat), rad(lat)
    local dlambda = rad(lon - clon)
    local cos_c = math.sin(phi0) * math.sin(phi)
        + math.cos(phi0) * math.cos(phi) * math.cos(dlambda)
    if cos_c > 1 then cos_c = 1 elseif cos_c < -1 then cos_c = -1 end
    local dist = R_EARTH_KM * math.acos(cos_c)
    local y = math.sin(dlambda) * math.cos(phi)
    local x = math.cos(phi0) * math.sin(phi)
        - math.sin(phi0) * math.cos(phi) * math.cos(dlambda)
    local bearing = deg(atan2(y, x)) % 360
    return dist, bearing
end

-- 経緯度に対するWeb Mercatorタイル座標（小数）。
function Projection.lonlat_to_tile_fraction(lat, lon, z)
    local n = 2 ^ z
    local x = (lon + 180) / 360 * n
    local phi = rad(lat)
    local y = (1 - math.log(math.tan(phi) + 1 / math.cos(phi))
        / math.pi) / 2 * n
    return x, y
end

-- 逆変換：小数タイル座標から経緯度へ。
function Projection.tile_fraction_to_lonlat(fx, fy, z)
    local n = 2 ^ z
    local lon = fx / n * 360 - 180
    local t = math.pi * (1 - 2 * fy / n)
    local lat = deg(math.atan((math.exp(t) - math.exp(-t)) / 2))
    return lat, lon
end

-- 中心の周囲range_kmの円を覆うタイル
-- （円の外接矩形、仕様書4.3）。
-- x、次にyの順に並べた{z=, x=, y=}の一覧を返す。
function Projection.tiles_for_range(clat, clon, range_km)
    local z = Projection.zoom_for_range(range_km)
    if not z then return {} end
    local dlat = range_km / 111.32
    local cos_lat = math.cos(rad(clat))
    if math.abs(cos_lat) < 0.01 then cos_lat = 0.01 end
    local dlon = range_km / (111.32 * cos_lat)
    local n = 2 ^ z
    local function clamp(v)
        if v < 0 then return 0 end
        if v > n - 1 then return n - 1 end
        return v
    end
    local fx0, fy1 = Projection.lonlat_to_tile_fraction(
        clat - dlat, clon - dlon, z)
    local fx1, fy0 = Projection.lonlat_to_tile_fraction(
        clat + dlat, clon + dlon, z)
    local x0, x1 = clamp(math.floor(fx0)), clamp(math.floor(fx1))
    local y0, y1 = clamp(math.floor(fy0)), clamp(math.floor(fy1))
    local tiles = {}
    for x = x0, x1 do
        for y = y0, y1 do
            tiles[#tiles + 1] = { z = z, x = x, y = y }
        end
    end
    return tiles
end

-- 複数レンジ分のタイルの和集合（地図更新の対象集合）。
-- {z,x,y}の一覧と、"z/x/y"をキーとする集合を返す。
function Projection.tiles_for_ranges(clat, clon, ranges)
    local seen = {}
    local tiles = {}
    for _, range_km in ipairs(ranges) do
        for _, t in ipairs(
                Projection.tiles_for_range(clat, clon, range_km)) do
            local key = t.z .. "/" .. t.x .. "/" .. t.y
            if not seen[key] then
                seen[key] = true
                tiles[#tiles + 1] = t
            end
        end
    end
    table.sort(tiles, function(a, b)
        if a.z ~= b.z then return a.z < b.z end
        if a.x ~= b.x then return a.x < b.x end
        return a.y < b.y
    end)
    return tiles, seen
end

-- 平坦なpts {x1,y1,x2,y2,...}に対する反復版Douglas-Peucker。
-- 新しい平坦配列を返す。（Phase 0の計測コードより。）
function Projection.simplify(pts, tol)
    local n = #pts / 2
    if n <= 2 then return pts end
    local keep_flag = { [1] = true, [n] = true }
    local stack = { 1, n }
    local tol2 = tol * tol
    while #stack > 0 do
        local last = table.remove(stack)
        local first = table.remove(stack)
        local x1, y1 = pts[first * 2 - 1], pts[first * 2]
        local x2, y2 = pts[last * 2 - 1], pts[last * 2]
        local dx, dy = x2 - x1, y2 - y1
        local len2 = dx * dx + dy * dy
        local max_d2, max_i = 0, nil
        for i = first + 1, last - 1 do
            local px, py = pts[i * 2 - 1], pts[i * 2]
            local d2
            if len2 == 0 then
                d2 = (px - x1) ^ 2 + (py - y1) ^ 2
            else
                local cross = dx * (py - y1) - dy * (px - x1)
                d2 = cross * cross / len2
            end
            if d2 > max_d2 then max_d2, max_i = d2, i end
        end
        if max_i and max_d2 > tol2 then
            keep_flag[max_i] = true
            stack[#stack + 1] = first
            stack[#stack + 1] = max_i
            stack[#stack + 1] = max_i
            stack[#stack + 1] = last
        end
    end
    local out = {}
    for i = 1, n do
        if keep_flag[i] then
            out[#out + 1] = pts[i * 2 - 1]
            out[#out + 1] = pts[i * 2]
        end
    end
    return out
end

return Projection
