--[[--
adsbdb.comのコールサイン検索による推定経路（仕様書6.2）。
便詳細画面を開いたときにだけ照会し、全機体への一括照会はしない。
結果はコールサインからの推定であり、実際の飛行と異なる場合が
ある。路線データは複製・再配布せず、ディスクへも保存しない。
純Luaであり、実際のHTTPSリクエストとJSONデコードはmain.lua側に
置き、ここはURL構築と応答解析だけを担う。
--]]--

local Route = {}

local function url_encode(s)
    return (s:gsub("[^%w%-_%.~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

-- 照会に使えるコールサインかどうか。空白や記号だけのものは除く。
function Route.usable_callsign(callsign)
    if type(callsign) ~= "string" then return nil end
    local cs = callsign:match("^%s*(.-)%s*$")
    if cs == "" or not cs:match("^[%w%-]+$") then return nil end
    return cs
end

function Route.build_url(callsign)
    local cs = Route.usable_callsign(callsign)
    if not cs then return nil end
    return "https://api.adsbdb.com/v0/callsign/" .. url_encode(cs)
end

local function trim(s)
    if type(s) ~= "string" then return nil end
    s = s:match("^%s*(.-)%s*$")
    if s == "" then return nil end
    return s
end

local function parse_airport(raw)
    if type(raw) ~= "table" then return nil end
    local airport = {
        iata = trim(raw.iata_code),
        icao = trim(raw.icao_code),
        name = trim(raw.name),
        municipality = trim(raw.municipality),
        country = trim(raw.country_name),
    }
    if not airport.iata and not airport.icao
            and not airport.name then
        return nil
    end
    return airport
end

-- デコード済み応答を解析する。経路が得られれば
-- {origin=, destination=, airline=} を返し、不明・形式不正では
-- nilを返す。不明時の応答は {"response":"unknown callsign"}。
function Route.parse(decoded)
    if type(decoded) ~= "table" then return nil end
    local response = decoded.response
    if type(response) ~= "table" then return nil end
    local flightroute = response.flightroute
    if type(flightroute) ~= "table" then return nil end
    local origin = parse_airport(flightroute.origin)
    local destination = parse_airport(flightroute.destination)
    if not origin and not destination then return nil end
    local airline = nil
    if type(flightroute.airline) == "table" then
        airline = trim(flightroute.airline.name)
    end
    return {
        origin = origin,
        destination = destination,
        airline = airline,
    }
end

-- 空港1件の表示行。例：「RJBB / KIX 関西国際空港（泉佐野市）」
function Route.airport_text(airport)
    if not airport then return "不明" end
    local codes = {}
    if airport.icao then codes[#codes + 1] = airport.icao end
    if airport.iata then codes[#codes + 1] = airport.iata end
    local text = table.concat(codes, " / ")
    if airport.name then
        text = text ~= "" and (text .. " " .. airport.name)
            or airport.name
    end
    if airport.municipality then
        text = text .. "（" .. airport.municipality .. "）"
    end
    return text
end

return Route
