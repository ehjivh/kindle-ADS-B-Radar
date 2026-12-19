--[[--
Pure geometry helpers for adsbradar: azimuthal equidistant projection
centered on the airspace profile, tile enumeration, and polyline
simplification. No KOReader dependencies; host-testable.

Module names in this plugin carry the adsbradar_ prefix because
package.loaded is shared across plugins (a plain "profiles" or
"projection" could collide with another plugin's module).
--]]--

local Projection = {}

local R_EARTH_KM = 6371.0
local rad = math.rad
local deg = math.deg
-- LuaJIT (device) has math.atan2; Lua 5.3+ (host) folded it
-- into two-argument math.atan.
local atan2 = math.atan2 or math.atan

Projection.RANGES_KM = { 10, 30, 50, 100, 200 }

-- Range -> zoom, fixed 1:1 (SPEC 4.3).
local ZOOM_FOR_RANGE = { [10] = 11, [30] = 10, [50] = 10,
    [100] = 9, [200] = 8 }

function Projection.zoom_for_range(range_km)
    return ZOOM_FOR_RANGE[range_km]
end

-- Douglas-Peucker tolerance in tile extent units (extent 4096),
-- roughly one screen pixel at each zoom (Phase 0 bench values).
local TOL_FOR_ZOOM = { [8] = 13, [9] = 13, [10] = 10, [11] = 5 }

function Projection.tolerance_for_zoom(z)
    return TOL_FOR_ZOOM[z] or 10
end

function Projection.is_valid_range(range_km)
    return ZOOM_FOR_RANGE[range_km] ~= nil
end

-- Azimuthal equidistant forward projection.
-- Returns x_km (east), y_km (north) relative to the center.
-- Distance from origin and bearing from origin are exact on the
-- sphere, which is what the range rings and bearing ticks mean.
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

-- Great-circle distance (km) and initial bearing (degrees, 0=N).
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

-- Web Mercator tile coordinates (fractional) for a lon/lat.
function Projection.lonlat_to_tile_fraction(lat, lon, z)
    local n = 2 ^ z
    local x = (lon + 180) / 360 * n
    local phi = rad(lat)
    local y = (1 - math.log(math.tan(phi) + 1 / math.cos(phi))
        / math.pi) / 2 * n
    return x, y
end

-- Inverse: fractional tile coordinates -> lon/lat.
function Projection.tile_fraction_to_lonlat(fx, fy, z)
    local n = 2 ^ z
    local lon = fx / n * 360 - 180
    local t = math.pi * (1 - 2 * fy / n)
    local lat = deg(math.atan((math.exp(t) - math.exp(-t)) / 2))
    return lat, lon
end

-- Tiles covering the circle of range_km around the center
-- (bounding rectangle of the circle, SPEC 4.3).
-- Returns a list of {z=, x=, y=} sorted by x then y.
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

-- Union of tiles for several ranges (map update target set).
-- Returns list of {z,x,y} and a set keyed "z/x/y".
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

-- Iterative Douglas-Peucker on flat pts {x1,y1,x2,y2,...}.
-- Returns a new flat array. (From the Phase 0 bench.)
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
