-- Minimal Mapbox Vector Tile (MVT/PBF) decoder for Phase 0 probing.
-- Pure Lua 5.1 / LuaJIT, no bit library: arithmetic only.
-- Decodes only the layers named in `wanted` (set table), and for each
-- feature keeps type, vt_code, vt_rdctg and geometry paths.

local sbyte = string.byte
local ssub = string.sub

local M = {}

-- Read a varint from buf at pos (1-based). Returns value, next_pos.
local function read_varint(buf, pos)
    local result = 0
    local shift = 1
    while true do
        local b = sbyte(buf, pos)
        pos = pos + 1
        result = result + (b % 128) * shift
        if b < 128 then
            return result, pos
        end
        shift = shift * 128
    end
end

-- Iterate protobuf fields in buf[start..finish].
-- fn(field_no, wire_type, value, vstart, vend):
--   wire 0: value is the varint; wire 2: value is nil and
--   buf[vstart..vend] is the payload; wire 1/5: skipped payload.
local function iter_fields(buf, start, finish, fn)
    local pos = start
    while pos <= finish do
        local key
        key, pos = read_varint(buf, pos)
        local field = math.floor(key / 8)
        local wire = key % 8
        if wire == 0 then
            local v
            v, pos = read_varint(buf, pos)
            fn(field, wire, v)
        elseif wire == 2 then
            local len
            len, pos = read_varint(buf, pos)
            fn(field, wire, nil, pos, pos + len - 1)
            pos = pos + len
        elseif wire == 5 then
            pos = pos + 4
        elseif wire == 1 then
            pos = pos + 8
        else
            error("bad wire type " .. wire)
        end
    end
end

local function zigzag(v)
    if v % 2 == 0 then return v / 2 end
    return -(v + 1) / 2
end

-- Decode geometry command stream into paths.
-- Each path: { pts = {x1,y1,x2,y2,...}, closed = bool }
local function decode_geometry(buf, start, finish)
    local paths = {}
    local path = nil
    local x, y = 0, 0
    local pos = start
    while pos <= finish do
        local cmd_word
        cmd_word, pos = read_varint(buf, pos)
        local cmd = cmd_word % 8
        local count = math.floor(cmd_word / 8)
        if cmd == 1 or cmd == 2 then -- MoveTo / LineTo
            for _ = 1, count do
                local dx, dy
                dx, pos = read_varint(buf, pos)
                dy, pos = read_varint(buf, pos)
                x = x + zigzag(dx)
                y = y + zigzag(dy)
                if cmd == 1 then
                    path = { pts = {}, closed = false }
                    paths[#paths + 1] = path
                end
                local pts = path.pts
                pts[#pts + 1] = x
                pts[#pts + 1] = y
            end
        elseif cmd == 7 then -- ClosePath
            if path then path.closed = true end
        else
            error("bad geometry command " .. cmd)
        end
    end
    return paths
end

local function parse_value(buf, start, finish)
    local value = nil
    iter_fields(buf, start, finish, function(field, wire, v, vs, ve)
        if field == 1 then
            value = ssub(buf, vs, ve)
        elseif field == 4 or field == 5 then
            value = v
        elseif field == 6 then
            value = zigzag(v)
        elseif field == 7 then
            value = (v ~= 0)
        end
        -- float/double values (fields 2/3) are not needed here
    end)
    return value
end

local function parse_layer(buf, start, finish, wanted)
    local name, extent = nil, 4096
    local keys, values, feature_ranges = {}, {}, {}
    iter_fields(buf, start, finish, function(field, wire, v, vs, ve)
        if field == 1 then
            name = ssub(buf, vs, ve)
        elseif field == 2 then
            feature_ranges[#feature_ranges + 1] = vs
            feature_ranges[#feature_ranges + 1] = ve
        elseif field == 3 then
            keys[#keys + 1] = ssub(buf, vs, ve)
        elseif field == 4 then
            values[#values + 1] = parse_value(buf, vs, ve)
        elseif field == 5 then
            extent = v
        end
    end)
    if not wanted[name] then
        return name, nil
    end
    local features = {}
    for i = 1, #feature_ranges, 2 do
        local fs, fe = feature_ranges[i], feature_ranges[i + 1]
        local ftype, vt_code, rdctg = 0, nil, nil
        local paths = nil
        local tags = {}
        iter_fields(buf, fs, fe, function(field, wire, v, vs, ve)
            if field == 2 then -- tags (packed)
                if wire == 0 then
                    tags[#tags + 1] = v
                else
                    local pos = vs
                    while pos <= ve do
                        local tv
                        tv, pos = read_varint(buf, pos)
                        tags[#tags + 1] = tv
                    end
                end
            elseif field == 3 then
                ftype = v
            elseif field == 4 then
                if wire == 0 then
                    -- non-packed geometry is not expected; ignore
                else
                    paths = decode_geometry(buf, vs, ve)
                end
            end
        end)
        for j = 1, #tags - 1, 2 do
            local k = keys[tags[j] + 1]
            if k == "vt_code" then
                vt_code = values[tags[j + 1] + 1]
            elseif k == "vt_rdctg" then
                rdctg = values[tags[j + 1] + 1]
            end
        end
        features[#features + 1] = {
            type = ftype, vt_code = vt_code, rdctg = rdctg, paths = paths,
        }
    end
    return name, { extent = extent, features = features }
end

-- decode(data, wanted) -> { layer_name = {extent=, features={...}}, ... },
-- plus a list of all layer names present.
function M.decode(data, wanted)
    local layers = {}
    local present = {}
    iter_fields(data, 1, #data, function(field, wire, v, vs, ve)
        if field == 3 then
            local name, layer = parse_layer(data, vs, ve, wanted)
            present[#present + 1] = name
            if layer then layers[name] = layer end
        end
    end)
    return layers, present
end

return M
