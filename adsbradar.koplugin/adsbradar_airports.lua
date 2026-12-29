--[[--
空港・滑走路オーバーレイの純粋ロジック（仕様書4.6、Phase 3）。

データは利用者がPC側スクリプト（tools/extract_airports.py）で
OurAirportsから抽出し、koreader/settings/adsbradar/airports_jp.json
へ配置したものを使う。コードのみ配布（決定D-01）のため、
データセットは同梱しない。ここはデコード済みJSONの検証、
レンジに応じた表示方式の選択、表示対象の抽出だけを担い、
描画とファイル入出力はmain.lua側に置く。
--]]--

local Airports = {}

-- ラベル表示数の上限（レンジが大きいほど空港が密集するため）。
Airports.MAX_LABELS = { code = 40, name = 25, runway = 15 }
-- 点として描く空港数の上限。
Airports.MAX_POINTS = 80

local TYPE_RANK = {
    large_airport = 1, medium_airport = 2, small_airport = 3,
}

local function is_number(v)
    return type(v) == "number" and v == v
end

local function trim(s)
    if type(s) ~= "string" then return nil end
    s = s:match("^%s*(.-)%s*$")
    if s == "" then return nil end
    return s
end

-- デコード済みJSONを検証して正規化する。
-- {meta=, airports=, runways_by_ident=}、またはnilと理由を返す。
-- 個別の不正な項目は落とし、有効な空港が1件も無ければ失敗とする。
function Airports.parse(decoded)
    if type(decoded) ~= "table" then
        return nil, "top level is not an object"
    end
    if type(decoded.airports) ~= "table" then
        return nil, "airports is not an array"
    end
    local airports = {}
    local seen = {}
    for _, raw in ipairs(decoded.airports) do
        if type(raw) == "table" then
            local ident = trim(raw.ident)
            if ident and not seen[ident]
                    and is_number(raw.lat) and is_number(raw.lon)
                    and raw.lat >= -90 and raw.lat <= 90
                    and raw.lon >= -180 and raw.lon <= 180
                    and TYPE_RANK[raw.type] then
                seen[ident] = true
                airports[#airports + 1] = {
                    ident = ident,
                    name = trim(raw.name),
                    type = raw.type,
                    lat = raw.lat,
                    lon = raw.lon,
                    iata = trim(raw.iata),
                    municipality = trim(raw.municipality),
                }
            end
        end
    end
    if #airports == 0 then
        return nil, "no valid airports"
    end
    -- 滑走路は空港識別子ごとにまとめる。閉鎖滑走路と両端座標の
    -- 無い滑走路は表示対象から外す（仕様書4.6）。
    local runways_by_ident = {}
    if type(decoded.runways) == "table" then
        for _, raw in ipairs(decoded.runways) do
            if type(raw) == "table" and seen[raw.airport]
                    and raw.closed ~= true
                    and is_number(raw.le_lat)
                    and is_number(raw.le_lon)
                    and is_number(raw.he_lat)
                    and is_number(raw.he_lon) then
                local list = runways_by_ident[raw.airport]
                if not list then
                    list = {}
                    runways_by_ident[raw.airport] = list
                end
                list[#list + 1] = {
                    le = trim(raw.le), he = trim(raw.he),
                    le_lat = raw.le_lat, le_lon = raw.le_lon,
                    he_lat = raw.he_lat, he_lon = raw.he_lon,
                    length_ft = is_number(raw.length_ft)
                        and raw.length_ft or nil,
                }
            end
        end
    end
    local meta = {}
    if type(decoded.meta) == "table" then
        meta.source = trim(decoded.meta.source)
        meta.generated_at = trim(decoded.meta.generated_at)
        meta.country = trim(decoded.meta.country)
    end
    return {
        meta = meta,
        airports = airports,
        runways_by_ident = runways_by_ident,
    }
end

-- レンジに応じた表示方式（仕様書4.6）：
-- 50km以上は点＋コード、30kmは点＋名称、10kmは滑走路線。
function Airports.display_mode(range_km)
    if range_km >= 50 then return "code" end
    if range_km > 10 then return "name" end
    return "runway"
end

-- 表示方式に応じたラベル文字列。コード方式ではIATAコードを
-- 優先し、無ければ空港識別子を使う。名称方式と滑走路方式では
-- 空港名を優先する。
function Airports.label_text(airport, mode)
    if mode == "code" then
        return airport.iata or airport.ident
    end
    return airport.name or airport.iata or airport.ident
end

-- 中心からレンジ内にある空港を表示対象として抽出する。
-- distance_fn(lat, lon) は中心からの距離kmを返す。
-- 戻り値は {airport=, dist_km=, mode=, label=, label_allowed=,
-- runways=} の一覧で、種別の大きい順・近い順に並ぶ。
-- ラベル上限を超えた分は label_allowed=false（点のみ描く）。
-- max_labels_override（任意）は軽量モードでラベル上限だけを
-- 下げるためのもので、点と滑走路線の対象は変えない。
function Airports.visible(data, range_km, distance_fn,
        max_labels_override)
    local mode = Airports.display_mode(range_km)
    local items = {}
    for _, airport in ipairs(data.airports) do
        local dist = distance_fn(airport.lat, airport.lon)
        if dist and dist <= range_km then
            items[#items + 1] = {
                airport = airport,
                dist_km = dist,
                mode = mode,
                label = Airports.label_text(airport, mode),
                runways = mode == "runway"
                    and data.runways_by_ident[airport.ident]
                    or nil,
            }
        end
    end
    table.sort(items, function(a, b)
        local ra = TYPE_RANK[a.airport.type] or 9
        local rb = TYPE_RANK[b.airport.type] or 9
        if ra ~= rb then return ra < rb end
        return a.dist_km < b.dist_km
    end)
    local max_labels = max_labels_override
        or Airports.MAX_LABELS[mode] or 20
    local out = {}
    for i, item in ipairs(items) do
        if i > Airports.MAX_POINTS then break end
        item.label_allowed = i <= max_labels
        out[#out + 1] = item
    end
    return out
end

-- 線分を中心原点・半径rの円でクリップする（km座標系）。
-- 滑走路線がレーダー円盤からはみ出さないようにするためである。
-- 円と交わらなければnilを返す。
function Airports.clip_segment_circle(x1, y1, x2, y2, r)
    local dx, dy = x2 - x1, y2 - y1
    local a = dx * dx + dy * dy
    if a == 0 then
        if x1 * x1 + y1 * y1 <= r * r then
            return x1, y1, x2, y2
        end
        return nil
    end
    local b = 2 * (x1 * dx + y1 * dy)
    local c = x1 * x1 + y1 * y1 - r * r
    local disc = b * b - 4 * a * c
    if disc < 0 then return nil end
    local root = math.sqrt(disc)
    local t0 = (-b - root) / (2 * a)
    local t1 = (-b + root) / (2 * a)
    if t1 < 0 or t0 > 1 then return nil end
    t0 = math.max(0, math.min(1, t0))
    t1 = math.max(0, math.min(1, t1))
    if t1 < t0 then return nil end
    return x1 + dx * t0, y1 + dy * t0,
        x1 + dx * t1, y1 + dy * t1
end

return Airports
