--[[--
adsb.fi client logic for adsbradar (SPEC chapter 5): query URL
construction, response normalization, range/ground/freshness
filtering, and label selection. Pure Lua; the actual HTTPS request
and JSON decoding live in main.lua so this stays host-testable.

Terms reminder: adsb.fi Open Data is personal, non-commercial use
only, 1 request/second max on public endpoints, attribution
required. This plugin polls at >=10 s intervals and shows the
attribution on screen.
--]]--

local Adsb = {}

Adsb.INTERVALS = { 10, 15, 20, 30, 60 }

local function round3(v)
    return math.floor(v * 1000 + 0.5) / 1000
end

-- Query radius in NM: display range converted, plus margin for the
-- rounded center and edge losses, capped at the API maximum.
function Adsb.query_radius_nm(range_km)
    local nm = math.ceil(range_km / 1.852) + 2
    if nm > 250 then nm = 250 end
    return nm
end

-- Center coordinates are rounded to 3 decimals (~100 m) for the
-- query; exact filtering happens locally (SPEC 3.5).
function Adsb.build_url(clat, clon, range_km)
    return string.format(
        "https://opendata.adsb.fi/api/v3/lat/%.3f/lon/%.3f/dist/%d",
        round3(clat), round3(clon), Adsb.query_radius_nm(range_km))
end

local function trim(s)
    if type(s) ~= "string" then return nil end
    s = s:match("^%s*(.-)%s*$")
    if s == "" then return nil end
    return s
end

-- Normalize one raw adsb.fi aircraft record. Returns nil when the
-- record has no position (never plotted, SPEC 5.3).
function Adsb.normalize(raw)
    if type(raw) ~= "table" then return nil end
    local lat, lon = tonumber(raw.lat), tonumber(raw.lon)
    if lat == nil or lon == nil then return nil end
    local ground = (raw.alt_baro == "ground")
    local alt_ft = nil
    if not ground then
        alt_ft = tonumber(raw.alt_baro) or tonumber(raw.alt_geom)
    end
    return {
        hex = trim(raw.hex) or "?",
        callsign = trim(raw.flight),
        registration = trim(raw.r),
        type_code = trim(raw.t),
        lat = lat, lon = lon,
        ground = ground,
        alt_ft = alt_ft,
        gs_kt = tonumber(raw.gs),
        track_deg = tonumber(raw.track)
            or tonumber(raw.true_heading)
            or tonumber(raw.mag_heading),
        baro_rate_fpm = tonumber(raw.baro_rate)
            or tonumber(raw.geom_rate),
        seen_pos_s = tonumber(raw.seen_pos),
        seen_s = tonumber(raw.seen),
    }
end

-- Freshness class from seen_pos and the polling interval:
-- "fresh", "stale" (draw dimmed), or "drop" (do not draw).
-- Thresholds follow SPEC 5.2: dim past 1.5 intervals, drop past 3.
function Adsb.freshness(seen_pos_s, interval_s)
    if seen_pos_s == nil then return "fresh" end
    local interval = interval_s or 20
    if seen_pos_s > interval * 3 then return "drop" end
    if seen_pos_s > interval * 1.5 then return "stale" end
    return "fresh"
end

-- Filter a decoded response body ({ac = {...}}) to displayable
-- aircraft. distance_fn(lat, lon) -> km from the exact center.
-- opts: { range_km=, show_ground=bool, interval_s= }
-- Each result gains dist_km and freshness fields.
function Adsb.filter(body, distance_fn, opts)
    local out = {}
    if type(body) ~= "table" or type(body.ac) ~= "table" then
        return out
    end
    for _, raw in ipairs(body.ac) do
        local ac = Adsb.normalize(raw)
        if ac then
            local dist = distance_fn(ac.lat, ac.lon)
            ac.dist_km = dist
            ac.freshness = Adsb.freshness(
                ac.seen_pos_s, opts.interval_s)
            if dist <= opts.range_km
                    and ac.freshness ~= "drop"
                    and (opts.show_ground or not ac.ground) then
                out[#out + 1] = ac
            end
        end
    end
    return out
end

-- Label text: callsign (or registration / hex), altitude, speed.
-- units: "ftkt" (default) or "metric".
function Adsb.label_text(ac, units)
    local name = ac.callsign or ac.registration or ac.hex
    local parts = { name }
    if ac.ground then
        parts[#parts + 1] = "GND"
    elseif ac.alt_ft then
        if units == "metric" then
            parts[#parts + 1] = string.format("%dm",
                math.floor(ac.alt_ft * 0.3048 + 0.5))
        elseif ac.alt_ft >= 10000 then
            parts[#parts + 1] = string.format("FL%d",
                math.floor(ac.alt_ft / 100 + 0.5))
        else
            parts[#parts + 1] = string.format("%dft",
                math.floor(ac.alt_ft + 0.5))
        end
    end
    if ac.gs_kt then
        if units == "metric" then
            parts[#parts + 1] = string.format("%dkm/h",
                math.floor(ac.gs_kt * 1.852 + 0.5))
        else
            parts[#parts + 1] = string.format("%dkt",
                math.floor(ac.gs_kt + 0.5))
        end
    end
    return table.concat(parts, " ")
end

-- Choose which aircraft get labels (SPEC 5.3): selected first,
-- then closer to center, then lower altitude. Collision avoidance
-- drops lower-priority labels whose rect overlaps an accepted one.
-- items: list of {ac=, x=, y=} screen positions.
-- measure_fn(text) -> w, h. Returns a set keyed by item index,
-- and label rects keyed the same way.
function Adsb.select_labels(items, max_labels, selected_hex,
        units, measure_fn)
    local order = {}
    for i, item in ipairs(items) do
        order[#order + 1] = i
    end
    table.sort(order, function(a, b)
        local aa, bb = items[a].ac, items[b].ac
        local a_sel = aa.hex == selected_hex
        local b_sel = bb.hex == selected_hex
        if a_sel ~= b_sel then return a_sel end
        if aa.dist_km ~= bb.dist_km then
            return (aa.dist_km or 1e9) < (bb.dist_km or 1e9)
        end
        return (aa.alt_ft or 1e9) < (bb.alt_ft or 1e9)
    end)
    local chosen = {}
    local rects = {}
    local accepted = {}
    for _, i in ipairs(order) do
        if #accepted >= max_labels then break end
        local item = items[i]
        local text = Adsb.label_text(item.ac, units)
        local w, h = measure_fn(text)
        local rect = {
            x = item.x + 14, y = item.y - math.floor(h / 2),
            w = w + 8, h = h + 4, text = text,
        }
        local collides = false
        for _, other in ipairs(accepted) do
            if rect.x < other.x + other.w
                    and other.x < rect.x + rect.w
                    and rect.y < other.y + other.h
                    and other.y < rect.y + rect.h then
                collides = true
                break
            end
        end
        if not collides then
            chosen[i] = true
            rects[i] = rect
            accepted[#accepted + 1] = rect
        end
    end
    return chosen, rects
end

-- Exponential backoff delay after n consecutive failures,
-- capped, never below the normal interval.
function Adsb.backoff_delay(interval_s, failures)
    if failures <= 0 then return interval_s end
    local delay = interval_s * (2 ^ math.min(failures, 4))
    if delay > 300 then delay = 300 end
    return delay
end

return Adsb
