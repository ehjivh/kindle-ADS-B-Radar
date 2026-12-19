--[[--
Shared vector tile cache for adsbradar (SPEC 4.4): extraction of
the needed layers from a decoded MVT tile, simplification, and a
versioned text cache format with checksum, one file per z/x/y.

Format v1 (text, so it can be inspected and repaired by hand):
  ADST1
  etag: <etag or ->
  fetched: <epoch>
  checksum: <adler-ish sum of payload bytes>
  <payload lines>
Payload lines:
  L <layer> <vt_code> <npaths>
  P <closed 0/1> <npoints> x1 y1 ...   (one per path)
Coordinates are tile extent units (extent 4096), already
simplified. Layer names are the GSI source layer names.
--]]--

local TileCache = {}

TileCache.WANTED_LAYERS = {
    WA = true, AdmBdry = true, RdCL = true,
    RailCL = true, RvrCL = true,
}

-- Keep rules from Phase 0 findings (REPORT.md section 1):
-- WA: sea/coast (51xx) and lakes (5231/5233/5242); river polygons
-- (5201 etc.) are dropped, they dominate the point count.
-- RdCL: national roads, expressways, prefectural roads only.
function TileCache.keep_feature(layer_name, feature)
    if layer_name == "WA" then
        local c = feature.vt_code or 0
        return (c >= 5100 and c < 5200)
            or c == 5231 or c == 5233 or c == 5242
    elseif layer_name == "RdCL" then
        return feature.rdctg == "国道"
            or feature.rdctg == "高速自動車国道等"
            or feature.rdctg == "都道府県道"
    end
    return TileCache.WANTED_LAYERS[layer_name] == true
end

-- Extract kept, simplified geometry from decoded MVT layers.
-- layers: output of adsbradar_mvt.decode. simplify_fn(pts, tol).
-- Returns a list of {layer=, vt_code=, paths={{closed=, pts=},...}}.
-- Paths of one feature stay grouped so polygon holes (islands in
-- the sea) fill correctly with the even-odd rule.
function TileCache.extract(layers, tolerance, simplify_fn)
    local features = {}
    -- Fixed layer order keeps cache files deterministic.
    for _, layer_name in ipairs(
            { "WA", "AdmBdry", "RvrCL", "RailCL", "RdCL" }) do
        local layer = layers[layer_name]
        if layer then
            for _, f in ipairs(layer.features) do
                if f.paths and TileCache.keep_feature(layer_name, f) then
                    local paths = {}
                    for _, path in ipairs(f.paths) do
                        if #path.pts >= 4 then
                            local pts = simplify_fn(path.pts, tolerance)
                            if #pts >= 4 then
                                paths[#paths + 1] = {
                                    closed = path.closed and true
                                        or false,
                                    pts = pts,
                                }
                            end
                        end
                    end
                    if #paths > 0 then
                        features[#features + 1] = {
                            layer = layer_name,
                            vt_code = f.vt_code or 0,
                            paths = paths,
                        }
                    end
                end
            end
        end
    end
    return features
end

local function checksum(text)
    -- Adler-32 style, arithmetic only (Lua 5.1 has no bit ops here).
    local a, b = 1, 0
    for i = 1, #text do
        a = (a + text:byte(i)) % 65521
        b = (b + a) % 65521
    end
    return b * 65536 + a
end
TileCache.checksum = checksum

function TileCache.encode(features, etag, fetched_at)
    local lines = {}
    for _, f in ipairs(features) do
        lines[#lines + 1] = string.format("L %s %d %d",
            f.layer, f.vt_code, #f.paths)
        for _, path in ipairs(f.paths) do
            local parts = {
                "P", path.closed and "1" or "0",
                tostring(math.floor(#path.pts / 2)),
            }
            for i = 1, #path.pts do
                parts[#parts + 1] =
                    tostring(math.floor(path.pts[i] + 0.5))
            end
            lines[#lines + 1] = table.concat(parts, " ")
        end
    end
    local payload = table.concat(lines, "\n")
    if payload ~= "" then payload = payload .. "\n" end
    local header = table.concat({
        "ADST1",
        "etag: " .. (etag or "-"),
        "fetched: " .. tostring(fetched_at or 0),
        "checksum: " .. tostring(checksum(payload)),
        "",
    }, "\n")
    return header .. "\n" .. payload
end

-- Decode a cache file. Returns features, meta {etag=, fetched=},
-- or nil and an error message (corrupt cache: caller deletes it).
function TileCache.decode(text)
    if type(text) ~= "string" then
        return nil, "not a string"
    end
    local header, payload = text:match(
        "^(ADST1\n.-\n)\n(.*)$")
    if not header then
        -- Empty payload: header ends with the blank line.
        header = text:match("^(ADST1\n.-\n)\n$")
        payload = ""
        if not header then
            return nil, "bad header"
        end
    end
    local etag = header:match("etag: ([^\n]*)")
    local fetched = tonumber(header:match("fetched: (%d+)"))
    local sum = tonumber(header:match("checksum: (%d+)"))
    if sum == nil or checksum(payload) ~= sum then
        return nil, "checksum mismatch"
    end
    local features = {}
    local current = nil
    for line in payload:gmatch("[^\n]+") do
        local layer, vt_code, npaths = line:match(
            "^L (%S+) (%-?%d+) (%d+)$")
        if layer then
            current = {
                layer = layer,
                vt_code = tonumber(vt_code),
                paths = {},
                _expected = tonumber(npaths),
            }
            features[#features + 1] = current
        else
            local closed, n, rest = line:match(
                "^P ([01]) (%d+) ?(.*)$")
            if not closed or not current then
                return nil, "bad payload line"
            end
            local pts = {}
            for num in rest:gmatch("%-?%d+") do
                pts[#pts + 1] = tonumber(num)
            end
            if #pts ~= tonumber(n) * 2 then
                return nil, "point count mismatch"
            end
            current.paths[#current.paths + 1] = {
                closed = closed == "1",
                pts = pts,
            }
        end
    end
    for _, f in ipairs(features) do
        if #f.paths ~= f._expected then
            return nil, "path count mismatch"
        end
        f._expected = nil
    end
    return features, {
        etag = (etag ~= "-" and etag or nil),
        fetched = fetched,
    }
end

function TileCache.tile_key(z, x, y)
    return z .. "/" .. x .. "/" .. y
end

-- Cache file path under the tiles directory. Flat naming
-- (z_x_y.adst) avoids creating per-zoom subdirectories.
function TileCache.tile_path(tiles_dir, z, x, y)
    return string.format("%s/%d_%d_%d.adst", tiles_dir, z, x, y)
end

return TileCache
