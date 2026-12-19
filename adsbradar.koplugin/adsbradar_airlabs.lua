--[[--
AirLabs Flight Schedules APIによる空港発着表と、APIキー未設定時の
近傍推定分類（仕様書6.4）。純Luaであり、実際のHTTPSリクエスト、
JSONデコード、ファイル入出力はmain.lua側に置く。ここはURL構築、
応答の正規化・分類・並べ替え、時刻表示だけを担う。

AirLabs無料プランは月1,000クエリ、個人利用である。キーは利用者が
端末へ配置し、コードやリポジトリには含めない。このモジュールは
キーを保持せず、URL構築のときに受け取るだけである。

公式ドキュメント（2026-12-19確認）：
https://airlabs.co/docs/schedules
GET https://airlabs.co/api/v9/schedules?dep_iata=KIX&api_key=...
応答は {"response": [便...]} または {"error": {...}}。
無料プランで明示されている項目は airline_iata、flight_iata、
flight_number、dep_iata、dep_time、arr_iata、arr_time であり、
推定・実績時刻、遅延、ターミナル、ゲート、状態はプランにより
欠ける場合があるため、欠落を前提に正規化する。
--]]--

local AirLabs = {}

-- 発着表キャッシュの有効秒数と、近傍推定の取得半径。
AirLabs.CACHE_SECONDS = 300
AirLabs.NEARBY_RANGE_KM = 30

local function trim(s)
    if type(s) == "number" then s = tostring(s) end
    if type(s) ~= "string" then return nil end
    s = s:match("^%s*(.-)%s*$")
    if s == "" then return nil end
    return s
end

local function url_encode(s)
    return (tostring(s):gsub("[^%w%-_%.~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

-- IATAコードの検証と正規化。3文字の英字のみを受け付け、
-- 小文字は大文字へ直す。不正ならnilを返す。
function AirLabs.normalize_iata(s)
    s = trim(s)
    if not s then return nil end
    s = s:upper()
    if not s:match("^%a%a%a$") then return nil end
    return s
end

-- キーファイル（airlabs_key.txt）の内容からAPIキーを取り出す。
-- 空行と「#」で始まるコメント行は読み飛ばし、最初に現れた
-- 空白を含まない行をキーとする。BOMと前後の空白、引用符は除く。
-- テンプレート（airlabs_key.txt.template）をそのまま置いた場合は
-- プレースホルダをキーと誤認しないようnilを返す。
function AirLabs.parse_key(text)
    if type(text) ~= "string" then return nil end
    text = text:gsub("^\239\187\191", "")
    for line in (text .. "\n"):gmatch("(.-)\n") do
        local value = trim(line)
        if value and value ~= "" and value:sub(1, 1) ~= "#" then
            value = value:match("^\"(.-)\"$") or value
            value = value:match("^'(.-)'$") or value
            if value == "" or value:find("%s")
                or value == "ここにAPIキーを貼る"
                or value:lower():find("your[_%- ]?api[_%- ]?key") then
                return nil
            end
            return value
        end
    end
    return nil
end

-- 発着表のURL。directionは "dep"（出発）または "arr"（到着）。
-- キーは呼び出し側から渡され、ここでは保持しない。
function AirLabs.build_url(direction, iata, api_key)
    local code = AirLabs.normalize_iata(iata)
    if not code or not trim(api_key) then return nil end
    local param = direction == "arr" and "arr_iata" or "dep_iata"
    return "https://airlabs.co/api/v9/schedules?"
        .. param .. "=" .. url_encode(code)
        .. "&api_key=" .. url_encode(trim(api_key))
end

local STATUS_JA = {
    scheduled = "予定",
    active = "飛行中",
    landed = "到着済",
    cancelled = "欠航",
}

function AirLabs.status_ja(status)
    return STATUS_JA[status] or "不明"
end

local function number_or_nil(v)
    local n = tonumber(v)
    return n
end

-- 便1件を正規化する。directionに応じた遅延分数と並べ替え用
-- 時刻を付ける。便名も相手空港も無い行は落とす。
local function normalize_flight(raw, direction)
    if type(raw) ~= "table" then return nil end
    local flight = {
        airline_iata = trim(raw.airline_iata),
        flight_iata = trim(raw.flight_iata),
        flight_icao = trim(raw.flight_icao),
        flight_number = trim(raw.flight_number),
        cs_airline_iata = trim(raw.cs_airline_iata),
        cs_flight_iata = trim(raw.cs_flight_iata),
        dep_iata = trim(raw.dep_iata),
        dep_icao = trim(raw.dep_icao),
        dep_terminal = trim(raw.dep_terminal),
        dep_gate = trim(raw.dep_gate),
        dep_time = trim(raw.dep_time),
        dep_estimated = trim(raw.dep_estimated),
        dep_actual = trim(raw.dep_actual),
        dep_delayed = number_or_nil(raw.dep_delayed),
        arr_iata = trim(raw.arr_iata),
        arr_icao = trim(raw.arr_icao),
        arr_terminal = trim(raw.arr_terminal),
        arr_gate = trim(raw.arr_gate),
        arr_baggage = trim(raw.arr_baggage),
        arr_time = trim(raw.arr_time),
        arr_estimated = trim(raw.arr_estimated),
        arr_actual = trim(raw.arr_actual),
        arr_delayed = number_or_nil(raw.arr_delayed),
        status = trim(raw.status),
        duration = number_or_nil(raw.duration),
        delayed = number_or_nil(raw.delayed),
    }
    if not flight.flight_iata and flight.airline_iata
            and flight.flight_number then
        flight.flight_iata = flight.airline_iata
            .. flight.flight_number
    end
    local other = direction == "arr"
        and flight.dep_iata or flight.arr_iata
    if not flight.flight_iata and not other then
        return nil
    end
    flight.other_iata = other
    flight.status_ja = AirLabs.status_ja(flight.status)
    -- コードシェア：cs_*があり、自社便名と異なる場合。
    flight.codeshare = flight.cs_flight_iata ~= nil
        and flight.cs_flight_iata ~= flight.flight_iata
    -- 遅延分数は方向側を優先し、無ければ共通のdelayedを使う。
    local delay = direction == "arr"
        and flight.arr_delayed or flight.dep_delayed
    if delay == nil then delay = flight.delayed end
    flight.delay_min = delay
    -- 並べ替えは対象方向の予定時刻順。欠けた場合は推定・実績、
    -- それも無ければ末尾へ回す。時刻文字列は辞書式で比較できる。
    local scheduled = direction == "arr"
        and flight.arr_time or flight.dep_time
    local estimated = direction == "arr"
        and flight.arr_estimated or flight.dep_estimated
    local actual = direction == "arr"
        and flight.arr_actual or flight.dep_actual
    flight.sort_key = scheduled or estimated or actual
        or "9999-99-99 99:99"
    return flight
end

-- デコード済み応答を解析する。成功時は便の一覧（予定時刻順）、
-- 失敗時はnilと理由を返す。エラー応答は {"error": {...}} で、
-- messageやcodeが入る場合がある。
function AirLabs.parse(decoded, direction)
    if type(decoded) ~= "table" then
        return nil, "応答がJSONではない"
    end
    if type(decoded.error) == "table" then
        local message = trim(decoded.error.message)
            or trim(decoded.error.code)
            or "AirLabsエラー"
        return nil, message
    end
    if type(decoded.response) ~= "table" then
        return nil, "応答形式が想定と異なる"
    end
    local flights = {}
    for _, raw in ipairs(decoded.response) do
        local flight = normalize_flight(raw, direction)
        if flight then
            flights[#flights + 1] = flight
        end
    end
    table.sort(flights, function(a, b)
        if a.sort_key ~= b.sort_key then
            return a.sort_key < b.sort_key
        end
        return (a.flight_iata or "") < (b.flight_iata or "")
    end)
    return flights
end

-- "2026-12-19 18:30" や "...T18:30:00" から "18:30" を取り出す。
function AirLabs.time_hhmm(s)
    if type(s) ~= "string" then return nil end
    local hh, mm = s:match("(%d%d):(%d%d)")
    if not hh then return nil end
    return hh .. ":" .. mm
end

-- 一覧に出す時刻。実績、推定、予定の順に優先し、どれを使ったか
-- （"actual"／"estimated"／"scheduled"）も返す。予定と異なる
-- 時刻を出す場合は、呼び出し側で遅延分数と併せて示す。
function AirLabs.display_time(flight, direction)
    local scheduled = direction == "arr"
        and flight.arr_time or flight.dep_time
    local estimated = direction == "arr"
        and flight.arr_estimated or flight.dep_estimated
    local actual = direction == "arr"
        and flight.arr_actual or flight.dep_actual
    if actual then
        return AirLabs.time_hhmm(actual), "actual"
    end
    if estimated then
        return AirLabs.time_hhmm(estimated), "estimated"
    end
    return AirLabs.time_hhmm(scheduled), "scheduled"
end

--------------------------------------------------------------------------
-- 近傍推定分類（APIキー未設定時のフォールバック）
--
-- 選択空港を中心にadsb.fiで取得した航空機を、距離・高度・
-- 昇降率・針路から到着推定／出発推定／地上へ分ける。
-- 時刻表や遅延は分からず、近傍を通過する便が混ざり得る。
--------------------------------------------------------------------------

-- 針路と空港方向の整合度。bearingは空港から機体への方位（度）。
-- 戻り値は接近成分と離脱成分（-1〜1）。針路が無ければ両方nil。
local function radial_components(track_deg, bearing_deg)
    if track_deg == nil or bearing_deg == nil then
        return nil, nil
    end
    local to_airport = bearing_deg + 180
    local approach = math.cos(
        math.rad(track_deg - to_airport))
    local depart = math.cos(math.rad(track_deg - bearing_deg))
    return approach, depart
end

-- 航空機1件の分類。"arr"（到着推定）／"dep"（出発推定）／
-- "ground"（地上）／nil（対象外）を返す。
-- acは正規化済み航空機に dist_km と bearing_deg（空港から
-- 機体への方位）を付けたもの。
function AirLabs.classify_nearby(ac)
    if type(ac) ~= "table" or ac.dist_km == nil then
        return nil
    end
    if ac.dist_km > AirLabs.NEARBY_RANGE_KM then
        return nil
    end
    if ac.ground then
        -- 地上機は空港敷地近傍だけを対象とし、近隣空港の
        -- 地上機を拾わないよう距離で絞る。
        if ac.dist_km <= 10 then return "ground" end
        return nil
    end
    local approach, depart = radial_components(
        ac.track_deg, ac.bearing_deg)
    if not approach then return nil end
    local rate = ac.baro_rate_fpm or 0
    local alt = ac.alt_ft or 99999
    -- 到着推定：降下しながら接近、または低高度で最終進入らしく
    -- 接近しているもの。
    if approach > 0.5
            and (rate <= -300 or (alt <= 3000 and rate < 100)) then
        return "arr"
    end
    -- 出発推定：上昇しながら離脱、または低高度で離陸直後らしく
    -- 離脱しているもの。
    if depart > 0.5
            and (rate >= 300 or (alt <= 3000 and rate > -100)) then
        return "dep"
    end
    -- 水平通過などは対象外とする（低優先として表示しない）。
    return nil
end

-- 航空機一覧を到着推定／出発推定／地上へ分け、各区分を
-- 空港に近い順に並べる。
function AirLabs.classify_nearby_list(aircraft)
    local out = { arr = {}, dep = {}, ground = {} }
    for _, ac in ipairs(aircraft or {}) do
        local category = AirLabs.classify_nearby(ac)
        if category then
            ac.nearby_category = category
            out[category][#out[category] + 1] = ac
        end
    end
    for _, list in pairs(out) do
        table.sort(list, function(a, b)
            return (a.dist_km or 1e9) < (b.dist_km or 1e9)
        end)
    end
    return out
end

return AirLabs
