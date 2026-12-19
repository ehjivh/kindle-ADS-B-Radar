--[[--
adsbdb.comのコールサイン検索による推定経路（仕様書6.2、6.4）。
照会は便詳細画面を開いたときと、空港タブ近傍推定で表示中の
ページの行について1件ずつ順に行う。全機体への一括照会はしない。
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

-- 空港1件の表示行。「PVG 上海浦東」「KIX 関西」のように
-- IATAコードと短い都市名で示す（空港タブと統一、仕様書6.2）。
-- short_name_fnは (iata, 空港名) から短い都市名を返す関数
-- （main.luaがAirLabs.short_nameを渡す）。短い都市名が
-- 得られない場合はadsbdbの空港名をそのまま付け、省略記号では
-- 切らない（描画側で字を小さくするか折り返す）。
-- 4文字レターコード（空港ICAOコード）は表示しない。
function Route.airport_short_text(airport, short_name_fn)
    if not airport then return "不明" end
    local iata = trim(airport.iata)
    if iata then
        local short = short_name_fn
            and short_name_fn(iata, airport.name) or nil
        if short then
            return iata .. " " .. short
        end
        if airport.name then
            return iata .. " " .. airport.name
        end
        return iata
    end
    return airport.name or airport.municipality or "不明"
end

-- 近傍推定の行に表示する「出発IATA → 到着IATA」。
-- 片方だけ欠けた場合は欠けた側を「—」とし、両方欠けた場合と
-- 経路自体が無い場合はnilを返す（呼び出し側が「経路不明」等の
-- 表示を決める）。4文字レターコードは表示しない。
function Route.iata_pair_text(route)
    if type(route) ~= "table" then return nil end
    local dep = route.origin and trim(route.origin.iata) or nil
    local arr = route.destination
        and trim(route.destination.iata) or nil
    if not dep and not arr then return nil end
    return (dep or "—") .. " → " .. (arr or "—")
end

--------------------------------------------------------------------------
-- 非ブロッキング照会用のHTTP応答解析（純Lua）
--------------------------------------------------------------------------

-- チャンク転送符号化の本文を復号する。終端チャンクまで
-- 届いていれば復号結果とtrue、不足していればnilとfalseを返す。
local function decode_chunked(body)
    local out = {}
    local pos = 1
    while true do
        local line_end = body:find("\r\n", pos, true)
        if not line_end then return nil, false end
        local size_text = body:sub(pos, line_end - 1)
            :match("^%s*([0-9a-fA-F]+)")
        if not size_text then return nil, false end
        local size = tonumber(size_text, 16)
        local data_start = line_end + 2
        if size == 0 then
            return table.concat(out), true
        end
        if #body < data_start + size + 1 then
            return nil, false
        end
        out[#out + 1] = body:sub(data_start, data_start + size - 1)
        pos = data_start + size + 2 -- データ直後のCRLFを飛ばす
    end
end

-- 生のHTTP応答を解析する。戻り値は
-- 状態コード, 本文, ヘッダー（小文字キー）, 完了したかどうか。
-- ヘッダーが揃っていない場合はnilを返す。本文の完了判定は
-- Content-Lengthとチャンク終端で行い、どちらも無い場合は
-- 接続が閉じるまで完了とみなさない（呼び出し側がclosedで確定）。
function Route.parse_http(raw)
    if type(raw) ~= "string" then return nil end
    local header_end = raw:find("\r\n\r\n", 1, true)
    if not header_end then return nil end
    local head = raw:sub(1, header_end - 1)
    local code = tonumber(head:match("^HTTP/%d%.%d%s+(%d+)"))
    if not code then return nil end
    local headers = {}
    for line in head:gmatch("[^\r\n]+") do
        local key, value = line:match("^([^:]+):%s*(.-)%s*$")
        if key then
            headers[key:lower()] = value
        end
    end
    local body = raw:sub(header_end + 4)
    local encoding = headers["transfer-encoding"]
    if encoding and encoding:lower():find("chunked", 1, true) then
        local decoded, complete = decode_chunked(body)
        return code, decoded, headers, complete
    end
    local length = tonumber(headers["content-length"])
    if length then
        if #body >= length then
            return code, body:sub(1, length), headers, true
        end
        return code, nil, headers, false
    end
    return code, body, headers, false
end

return Route
