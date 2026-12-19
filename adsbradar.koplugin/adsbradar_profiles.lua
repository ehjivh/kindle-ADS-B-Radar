--[[--
Airspace profiles for adsbradar (SPEC chapter 3): built-in presets,
validation, and the profiles.json codec.

The JSON codec is hand-rolled and pure Lua so that (a) it is
host-testable, (b) it does not depend on which JSON module the
running KOReader build exposes, and (c) the file stays editable on
a PC over USB. It handles the subset of JSON this plugin writes,
plus generic objects/arrays/strings/numbers/booleans/null on read.
--]]--

local Profiles = {}

Profiles.MAX_PROFILES = 32
Profiles.RANGES_KM = { 10, 30, 50, 100, 200 }

-- Built-in presets (SPEC 3.2). Coordinates are airspace centers,
-- not navigation reference points. Airport coordinates are the
-- OurAirports values verified 2026-12-19 (Phase 0). No personal
-- coordinates are bundled.
Profiles.BUILTINS = {
    { id = "builtin_misato", name = "紀美野（みさと天文台）",
      lat = 34.144528, lon = 135.406139, default_range_km = 50,
      kind = "builtin" },
    { id = "builtin_kainan", name = "海南市（市役所付近）",
      lat = 34.157500, lon = 135.239690, default_range_km = 30,
      kind = "builtin" },
    { id = "builtin_rjbb", name = "関西国際空港（RJBB）",
      lat = 34.427299, lon = 135.244003, default_range_km = 50,
      kind = "builtin" },
    { id = "builtin_rjoo", name = "大阪国際空港・伊丹（RJOO）",
      lat = 34.780853, lon = 135.440829, default_range_km = 30,
      kind = "builtin" },
    { id = "builtin_rjtt", name = "東京国際空港・羽田（RJTT）",
      lat = 35.549678, lon = 139.786958, default_range_km = 50,
      kind = "builtin" },
    { id = "builtin_rjaa", name = "成田国際空港（RJAA）",
      lat = 35.768580, lon = 140.388714, default_range_km = 50,
      kind = "builtin" },
    { id = "builtin_rjff", name = "福岡空港（RJFF）",
      lat = 33.585899, lon = 130.451004, default_range_km = 50,
      kind = "builtin" },
    { id = "builtin_roah", name = "那覇空港（ROAH）",
      lat = 26.192437, lon = 127.639804, default_range_km = 50,
      kind = "builtin" },
}

local function is_valid_range(range_km)
    for _, r in ipairs(Profiles.RANGES_KM) do
        if r == range_km then return true end
    end
    return false
end
Profiles.is_valid_range = is_valid_range

-- Validate raw editor input. lat/lon/range may be strings.
-- Returns a profile table, or nil and a Japanese reason.
function Profiles.validate(name, lat, lon, range_km)
    if type(name) ~= "string" then
        return nil, "名称が入力されていない"
    end
    name = name:match("^%s*(.-)%s*$")
    if name == "" then
        return nil, "名称が空である"
    end
    if #name > 120 then
        return nil, "名称が長すぎる"
    end
    lat = tonumber(lat)
    if lat == nil or lat ~= lat then
        return nil, "緯度が数値でない"
    end
    if lat < -90 or lat > 90 then
        return nil, "緯度は -90〜90 の範囲で入力する"
    end
    lon = tonumber(lon)
    if lon == nil or lon ~= lon then
        return nil, "経度が数値でない"
    end
    if lon < -180 or lon > 180 then
        return nil, "経度は -180〜180 の範囲で入力する"
    end
    range_km = tonumber(range_km)
    if not is_valid_range(range_km) then
        return nil, "レンジは 10／30／50／100／200 のいずれか"
    end
    return {
        name = name, lat = lat, lon = lon,
        default_range_km = range_km,
    }
end

function Profiles.new_user_id(existing_ids, now)
    local base = "user_" .. tostring(now or os.time())
    local id = base
    local i = 1
    while existing_ids[id] do
        i = i + 1
        id = base .. "_" .. i
    end
    return id
end

--------------------------------------------------------------------------
-- Minimal JSON codec
--------------------------------------------------------------------------

local function json_escape(s)
    return (s:gsub('[%z\1-\31\\"]', function(c)
        if c == '"' then return '\\"' end
        if c == '\\' then return '\\\\' end
        if c == '\n' then return '\\n' end
        if c == '\r' then return '\\r' end
        if c == '\t' then return '\\t' end
        return string.format('\\u%04x', c:byte())
    end))
end

local function encode_value(v, out)
    local t = type(v)
    if t == "nil" then
        out[#out + 1] = "null"
    elseif t == "boolean" then
        out[#out + 1] = v and "true" or "false"
    elseif t == "number" then
        if v == math.floor(v) and math.abs(v) < 1e15 then
            out[#out + 1] = string.format("%d", v)
        else
            out[#out + 1] = string.format("%.10g", v)
        end
    elseif t == "string" then
        out[#out + 1] = '"' .. json_escape(v) .. '"'
    elseif t == "table" then
        if v[1] ~= nil or next(v) == nil and v._array then
            out[#out + 1] = "["
            for i, item in ipairs(v) do
                if i > 1 then out[#out + 1] = "," end
                encode_value(item, out)
            end
            out[#out + 1] = "]"
        else
            local keys = {}
            for k in pairs(v) do
                if k ~= "_array" then keys[#keys + 1] = k end
            end
            table.sort(keys)
            out[#out + 1] = "{"
            for i, k in ipairs(keys) do
                if i > 1 then out[#out + 1] = "," end
                out[#out + 1] = '"' .. json_escape(tostring(k)) .. '":'
                encode_value(v[k], out)
            end
            out[#out + 1] = "}"
        end
    else
        error("cannot encode " .. t)
    end
end

function Profiles.json_encode(v)
    local out = {}
    encode_value(v, out)
    return table.concat(out)
end

-- Decode JSON. Returns value, or nil and an error message.
-- null decodes to nil (object keys with null simply vanish).
function Profiles.json_decode(text)
    if type(text) ~= "string" then
        return nil, "not a string"
    end
    local pos = 1
    local len = #text
    local parse_value
    local function skip_ws()
        while pos <= len do
            local c = text:sub(pos, pos)
            if c == " " or c == "\t" or c == "\n" or c == "\r" then
                pos = pos + 1
            else
                break
            end
        end
    end
    local function parse_string()
        -- pos at opening quote
        pos = pos + 1
        local parts = {}
        while pos <= len do
            local c = text:sub(pos, pos)
            if c == '"' then
                pos = pos + 1
                return table.concat(parts)
            elseif c == "\\" then
                local e = text:sub(pos + 1, pos + 1)
                if e == "n" then parts[#parts + 1] = "\n"
                elseif e == "t" then parts[#parts + 1] = "\t"
                elseif e == "r" then parts[#parts + 1] = "\r"
                elseif e == "b" then parts[#parts + 1] = "\b"
                elseif e == "f" then parts[#parts + 1] = "\f"
                elseif e == "/" then parts[#parts + 1] = "/"
                elseif e == "\\" then parts[#parts + 1] = "\\"
                elseif e == '"' then parts[#parts + 1] = '"'
                elseif e == "u" then
                    local hex = text:sub(pos + 2, pos + 5)
                    local code = tonumber(hex, 16)
                    if not code then error("bad \\u escape") end
                    -- encode as UTF-8 (BMP only; surrogate pairs
                    -- are not expected in this file)
                    if code < 0x80 then
                        parts[#parts + 1] = string.char(code)
                    elseif code < 0x800 then
                        parts[#parts + 1] = string.char(
                            0xC0 + math.floor(code / 0x40),
                            0x80 + code % 0x40)
                    else
                        parts[#parts + 1] = string.char(
                            0xE0 + math.floor(code / 0x1000),
                            0x80 + math.floor(code / 0x40) % 0x40,
                            0x80 + code % 0x40)
                    end
                    pos = pos + 4
                else
                    error("bad escape")
                end
                pos = pos + 2
            else
                parts[#parts + 1] = c
                pos = pos + 1
            end
        end
        error("unterminated string")
    end
    parse_value = function()
        skip_ws()
        if pos > len then error("unexpected end") end
        local c = text:sub(pos, pos)
        if c == "{" then
            pos = pos + 1
            local obj = {}
            skip_ws()
            if text:sub(pos, pos) == "}" then
                pos = pos + 1
                return obj
            end
            while true do
                skip_ws()
                if text:sub(pos, pos) ~= '"' then
                    error("expected object key")
                end
                local key = parse_string()
                skip_ws()
                if text:sub(pos, pos) ~= ":" then
                    error("expected ':'")
                end
                pos = pos + 1
                obj[key] = parse_value()
                skip_ws()
                local d = text:sub(pos, pos)
                if d == "}" then
                    pos = pos + 1
                    return obj
                elseif d ~= "," then
                    error("expected ',' or '}'")
                end
                pos = pos + 1
            end
        elseif c == "[" then
            pos = pos + 1
            local arr = { _array = true }
            skip_ws()
            if text:sub(pos, pos) == "]" then
                pos = pos + 1
                return arr
            end
            while true do
                arr[#arr + 1] = parse_value()
                skip_ws()
                local d = text:sub(pos, pos)
                if d == "]" then
                    pos = pos + 1
                    return arr
                elseif d ~= "," then
                    error("expected ',' or ']'")
                end
                pos = pos + 1
            end
        elseif c == '"' then
            return parse_string()
        elseif text:sub(pos, pos + 3) == "true" then
            pos = pos + 4
            return true
        elseif text:sub(pos, pos + 4) == "false" then
            pos = pos + 5
            return false
        elseif text:sub(pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        else
            local num = text:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
            if not num or num == "" or num == "-" then
                error("bad value at " .. pos)
            end
            pos = pos + #num
            return tonumber(num)
        end
    end
    local ok, result = pcall(parse_value)
    if not ok then
        return nil, tostring(result)
    end
    skip_ws()
    if pos <= len then
        return nil, "trailing data at " .. pos
    end
    return result
end

--------------------------------------------------------------------------
-- profiles.json file model
--
-- {
--   "version": 1,
--   "current_id": "...", "default_id": "...",
--   "range_overrides": { "builtin_rjbb": 30, ... },
--   "profiles": [ user profiles only ]
-- }
-- Built-ins always come from code; only their default-range
-- write-back is persisted, as range_overrides.
--------------------------------------------------------------------------

function Profiles.empty_state()
    return {
        current_id = Profiles.BUILTINS[1].id,
        default_id = Profiles.BUILTINS[1].id,
        range_overrides = {},
        user_profiles = {},
    }
end

-- Parse profiles.json text into a state table.
-- Returns state, or nil and an error message when corrupt.
function Profiles.decode_state(text)
    local data, err = Profiles.json_decode(text)
    if data == nil then
        return nil, err
    end
    if type(data) ~= "table" then
        return nil, "top level is not an object"
    end
    local state = Profiles.empty_state()
    if type(data.current_id) == "string" then
        state.current_id = data.current_id
    end
    if type(data.default_id) == "string" then
        state.default_id = data.default_id
    end
    if type(data.range_overrides) == "table" then
        for id, range_km in pairs(data.range_overrides) do
            if is_valid_range(range_km) then
                state.range_overrides[id] = range_km
            end
        end
    end
    if data.profiles ~= nil then
        if type(data.profiles) ~= "table" then
            return nil, "profiles is not an array"
        end
        local seen = {}
        for _, p in ipairs(data.profiles) do
            if type(p) ~= "table" or type(p.id) ~= "string"
                    or seen[p.id] then
                return nil, "bad profile entry"
            end
            local valid, reason = Profiles.validate(
                p.name, p.lat, p.lon, p.default_range_km)
            if not valid then
                return nil, "bad profile " .. p.id .. ": " .. reason
            end
            seen[p.id] = true
            valid.id = p.id
            valid.kind = "user"
            if type(p.note) == "string" then
                valid.note = p.note
            end
            state.user_profiles[#state.user_profiles + 1] = valid
        end
    end
    if #state.user_profiles + #Profiles.BUILTINS
            > Profiles.MAX_PROFILES then
        return nil, "too many profiles"
    end
    return state
end

function Profiles.encode_state(state)
    local profiles = { _array = true }
    for _, p in ipairs(state.user_profiles) do
        profiles[#profiles + 1] = {
            id = p.id, name = p.name, lat = p.lat, lon = p.lon,
            default_range_km = p.default_range_km,
            kind = "user", note = p.note,
        }
    end
    return Profiles.json_encode({
        version = 1,
        current_id = state.current_id,
        default_id = state.default_id,
        range_overrides = state.range_overrides,
        profiles = profiles,
    }) .. "\n"
end

-- All profiles in display order: built-ins (with range overrides
-- applied) followed by user profiles. Returns fresh tables.
function Profiles.all(state)
    local out = {}
    for _, b in ipairs(Profiles.BUILTINS) do
        out[#out + 1] = {
            id = b.id, name = b.name, lat = b.lat, lon = b.lon,
            default_range_km = state.range_overrides[b.id]
                or b.default_range_km,
            kind = "builtin",
        }
    end
    for _, p in ipairs(state.user_profiles) do
        out[#out + 1] = {
            id = p.id, name = p.name, lat = p.lat, lon = p.lon,
            default_range_km = p.default_range_km,
            kind = "user", note = p.note,
        }
    end
    return out
end

function Profiles.find(state, id)
    for _, p in ipairs(Profiles.all(state)) do
        if p.id == id then return p end
    end
    return nil
end

return Profiles
