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

--------------------------------------------------------------------------
-- 実効時刻（日跨ぎ対応の並べ替え用タイムスタンプ）
--
-- 実績→推定・変更後→定刻の優先順位で、日付を含むUnix秒を
-- 算出する。「HH:MM」文字列比較では深夜0時をまたぐ便の順序が
-- 逆転するため使わない。*_utc項目があればそれをUTCとして
-- 優先し、無ければ現地時刻項目を端末のタイムゾーンで解釈する。
-- os.timeのタイムゾーン依存を避けるため、暦日からUnix秒への
-- 変換は算術だけで行う（Lua 5.1互換）。
--------------------------------------------------------------------------

-- 暦日（グレゴリオ暦）から1970-01-01までの日数。
local function days_from_civil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = (m + 9) % 12
    local doy = math.floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4)
        - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

local function epoch_from_fields(y, mo, d, h, mi, s)
    return days_from_civil(y, mo, d) * 86400
        + h * 3600 + mi * 60 + (s or 0)
end

local DAYS_IN_MONTH = {
    31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31,
}

-- "2026-12-19 23:55"／"2026-12-19T23:55:00"をUTCの日時として
-- Unix秒へ変換する。解釈できない場合はnilを返す。
function AirLabs.epoch_utc(s)
    if type(s) ~= "string" then return nil end
    local y, mo, d, h, mi, sec = s:match(
        "^(%d%d%d%d)-(%d%d)-(%d%d)[ T](%d%d):(%d%d):?(%d?%d?)")
    if not y then return nil end
    y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
    h, mi = tonumber(h), tonumber(mi)
    sec = tonumber(sec) or 0
    if mo < 1 or mo > 12 or h > 23 or mi > 59 or sec > 59 then
        return nil
    end
    local dim = DAYS_IN_MONTH[mo]
    if mo == 2 and (y % 4 == 0
            and (y % 100 ~= 0 or y % 400 == 0)) then
        dim = 29
    end
    if d < 1 or d > dim then return nil end
    return epoch_from_fields(y, mo, d, h, mi, sec)
end

-- 端末ローカル時刻のUTCからのずれ（秒）。現在時刻のローカル
-- 表現とUTC表現の差から求めるため、端末設定に追随する。
-- 求められない環境では日本標準時（UTC+9）を仮定する。
local cached_utc_offset = nil
function AirLabs.local_utc_offset(now)
    if cached_utc_offset ~= nil and now == nil then
        return cached_utc_offset
    end
    now = now or os.time()
    local lt = os.date("*t", now)
    local ut = os.date("!*t", now)
    local offset
    if lt and ut then
        offset = epoch_from_fields(lt.year, lt.month, lt.day,
                lt.hour, lt.min, lt.sec)
            - epoch_from_fields(ut.year, ut.month, ut.day,
                ut.hour, ut.min, ut.sec)
    else
        offset = 9 * 3600
    end
    if now ~= nil then cached_utc_offset = offset end
    return offset
end

-- 異常な推定／実績時刻のガード閾値。定刻からこの秒数以上
-- （±6時間以上）乖離した推定・実績は、日付ズレ等の異常値と
-- みなして無視し、定刻へフォールバックする。実効時刻・遅延
-- 表示・時刻併記のすべてに適用し、ガードに掛かった推定では
-- 遅延バッジを出さない。
AirLabs.MAX_TIME_DEVIATION_S = 6 * 3600

-- 段階の時刻をUnix秒へ変換する。*_utc項目を優先し、無ければ
-- 現地時刻項目をutc_offset（省略時は端末のずれ）で解釈する。
local function stage_epoch(flight, field, utc_offset)
    local epoch = AirLabs.epoch_utc(flight[field .. "_utc"])
    if epoch then return epoch end
    epoch = AirLabs.epoch_utc(flight[field])
    if epoch then
        local offset = utc_offset
        if offset == nil then
            offset = AirLabs.local_utc_offset()
        end
        return epoch - offset
    end
    return nil
end

local function direction_prefix(direction)
    return direction == "arr" and "arr" or "dep"
end

-- 推定／実績（kindは"actual"／"estimated"）がガードを
-- 通過するか。定刻が解釈できない場合や対象時刻自体が
-- 解釈できない場合は、判定材料が無いため通過させる。
function AirLabs.stage_time_ok(flight, direction, kind,
        utc_offset)
    if type(flight) ~= "table" then return false end
    local prefix = direction_prefix(direction)
    local epoch = stage_epoch(
        flight, prefix .. "_" .. kind, utc_offset)
    if not epoch then return true end
    local scheduled = stage_epoch(
        flight, prefix .. "_time", utc_offset)
    if not scheduled then return true end
    return math.abs(epoch - scheduled)
        < AirLabs.MAX_TIME_DEVIATION_S
end

-- 便の実効時刻（Unix秒）と採用した段階
-- （"actual"／"estimated"／"scheduled"）を返す。
-- 実績→推定→定刻の順に、ガードを通過した最初の段階を採る。
-- どの時刻も解釈できなければnilを返す。
function AirLabs.effective_time(flight, direction, utc_offset)
    if type(flight) ~= "table" then return nil end
    local prefix = direction_prefix(direction)
    for _, kind in ipairs({ "actual", "estimated" }) do
        local epoch = stage_epoch(
            flight, prefix .. "_" .. kind, utc_offset)
        if epoch and AirLabs.stage_time_ok(
                flight, direction, kind, utc_offset) then
            return epoch, kind
        end
    end
    local scheduled = stage_epoch(
        flight, prefix .. "_time", utc_offset)
    if scheduled then return scheduled, "scheduled" end
    return nil
end

-- 実効時刻の昇順に並べ替える（時刻不明は末尾、同時刻は便名順）。
local function sort_by_effective(flights, direction)
    local decorated = {}
    for i, flight in ipairs(flights) do
        decorated[i] = {
            flight = flight,
            effective = AirLabs.effective_time(flight, direction),
        }
    end
    table.sort(decorated, function(a, b)
        if a.effective == nil or b.effective == nil then
            if a.effective ~= b.effective then
                return a.effective ~= nil
            end
        elseif a.effective ~= b.effective then
            return a.effective < b.effective
        end
        return (a.flight.flight_iata or "")
            < (b.flight.flight_iata or "")
    end)
    for i, entry in ipairs(decorated) do
        flights[i] = entry.flight
    end
    return flights
end

-- 発着表の表示順を決める。基準時刻cutoff＝現在時刻の10分前と
-- し、実効時刻がcutoff以降の便（直前10分以内と未来の便）を
-- 先頭グループとして実効時刻の昇順に並べ、cutoffより前の便は
-- 末尾グループとして同じく昇順に並べる。hide_pastが真の場合は
-- 末尾グループを表示しない。時刻不明の便は最後に置く
-- （非表示設定でも落とさない）。集約後の代表便の実効時刻で
-- 判定するため、集約済み一覧へそのまま適用できる。
-- 元の一覧は変更せず、新しい一覧を返す。
function AirLabs.order_flights(flights, direction, now,
        hide_past, utc_offset)
    local cutoff = (now or os.time()) - 600
    local decorated = {}
    for _, flight in ipairs(flights or {}) do
        local effective = AirLabs.effective_time(
            flight, direction, utc_offset)
        if not (hide_past and effective
                and effective < cutoff) then
            local group
            if effective == nil then
                group = 2
            elseif effective >= cutoff then
                group = 0
            else
                group = 1
            end
            decorated[#decorated + 1] = {
                flight = flight,
                effective = effective,
                group = group,
            }
        end
    end
    table.sort(decorated, function(a, b)
        if a.group ~= b.group then
            return a.group < b.group
        end
        if a.effective == nil or b.effective == nil then
            if a.effective ~= b.effective then
                return a.effective ~= nil
            end
        elseif a.effective ~= b.effective then
            return a.effective < b.effective
        end
        return (a.flight.flight_iata or "")
            < (b.flight.flight_iata or "")
    end)
    local out = {}
    for i, entry in ipairs(decorated) do
        out[i] = entry.flight
    end
    return out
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
        dep_time_utc = trim(raw.dep_time_utc),
        dep_estimated = trim(raw.dep_estimated),
        dep_estimated_utc = trim(raw.dep_estimated_utc),
        dep_actual = trim(raw.dep_actual),
        dep_actual_utc = trim(raw.dep_actual_utc),
        dep_delayed = number_or_nil(raw.dep_delayed),
        arr_iata = trim(raw.arr_iata),
        arr_icao = trim(raw.arr_icao),
        arr_terminal = trim(raw.arr_terminal),
        arr_gate = trim(raw.arr_gate),
        arr_baggage = trim(raw.arr_baggage),
        arr_time = trim(raw.arr_time),
        arr_time_utc = trim(raw.arr_time_utc),
        arr_estimated = trim(raw.arr_estimated),
        arr_estimated_utc = trim(raw.arr_estimated_utc),
        arr_actual = trim(raw.arr_actual),
        arr_actual_utc = trim(raw.arr_actual_utc),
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
    local scheduled = direction == "arr"
        and flight.arr_time or flight.dep_time
    local estimated = direction == "arr"
        and flight.arr_estimated or flight.dep_estimated
    local actual = direction == "arr"
        and flight.arr_actual or flight.dep_actual
    -- 異常時刻ガード：推定・実績が定刻から±6時間以上乖離
    -- する場合は無視して定刻へフォールバックする。実績が
    -- ガードに掛かっても推定が正常なら推定を採る。どちらも
    -- ガードに掛かった場合は遅延表示も定刻扱い（0分）とし、
    -- 遅延バッジを出さない。
    local changed = nil
    if actual and AirLabs.stage_time_ok(
            flight, direction, "actual") then
        changed = actual
    elseif estimated and AirLabs.stage_time_ok(
            flight, direction, "estimated") then
        changed = estimated
    end
    if (actual or estimated) and not changed then
        delay = 0
    end
    flight.delay_min = delay
    flight.scheduled_time = scheduled
    flight.changed_time = changed
    flight.sort_key = scheduled or "9999-99-99 99:99"
    -- 実効時刻（実績→推定→定刻、日付を含むUnix秒）。
    -- 表示順の判定はorder_flightsで現在時刻を基準に改めて行う。
    flight.effective_time, flight.effective_kind =
        AirLabs.effective_time(flight, direction)
    return flight
end

-- デコード済み応答を解析する。成功時は便の一覧（実効時刻順）、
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
    -- 実効時刻（実績→推定→定刻）の昇順。時刻不明の便は
    -- 末尾へ回し、同時刻は便名で安定させる。現在時刻を基準と
    -- した過去便の後回しは、表示時にorder_flightsで行う。
    return sort_by_effective(flights, direction)
end

-- "2026-12-19 18:30" や "...T18:30:00" から "18:30" を取り出す。
function AirLabs.time_hhmm(s)
    if type(s) ~= "string" then return nil end
    local hh, mm = s:match("(%d%d):(%d%d)")
    if not hh then return nil end
    return hh .. ":" .. mm
end

-- 一覧に出す時刻。実績、推定、予定の順に優先し、どれを使ったか
-- （"actual"／"estimated"／"scheduled"）も返す。定刻から
-- ±6時間以上乖離した推定・実績は異常値として無視する。
function AirLabs.display_time(flight, direction)
    local scheduled = direction == "arr"
        and flight.arr_time or flight.dep_time
    local estimated = direction == "arr"
        and flight.arr_estimated or flight.dep_estimated
    local actual = direction == "arr"
        and flight.arr_actual or flight.dep_actual
    if actual and AirLabs.stage_time_ok(
            flight, direction, "actual") then
        return AirLabs.time_hhmm(actual), "actual"
    end
    if estimated and AirLabs.stage_time_ok(
            flight, direction, "estimated") then
        return AirLabs.time_hhmm(estimated), "estimated"
    end
    return AirLabs.time_hhmm(scheduled), "scheduled"
end

--------------------------------------------------------------------------
-- 表表示用の整形（コードシェア集約、短い都市名、時刻併記など）
--
-- E-Inkのフォントに無い記号（省略記号など）は使わず、ASCIIと
-- 日本語だけで表す。便名後の文字化けは、列幅不足による省略
-- 記号の描画が原因だったため、表では切り詰め自体を行わない。
--------------------------------------------------------------------------

-- 時刻列の表示。定刻と推定・実績が異なる場合は
-- 「21:38->23:11」と併記する（矢印はASCIIで書く）。
-- 定刻から±6時間以上乖離した推定・実績は異常値として
-- 無視し、定刻だけを表示する。
function AirLabs.time_pair_text(flight, direction)
    local scheduled = direction == "arr"
        and flight.arr_time or flight.dep_time
    local estimated = direction == "arr"
        and flight.arr_estimated or flight.dep_estimated
    local actual = direction == "arr"
        and flight.arr_actual or flight.dep_actual
    local changed = nil
    if actual and AirLabs.stage_time_ok(
            flight, direction, "actual") then
        changed = actual
    elseif estimated and AirLabs.stage_time_ok(
            flight, direction, "estimated") then
        changed = estimated
    end
    local sched_hhmm = AirLabs.time_hhmm(scheduled)
    local changed_hhmm = AirLabs.time_hhmm(changed)
    if sched_hhmm and changed_hhmm
            and changed_hhmm ~= sched_hhmm then
        return sched_hhmm .. "->" .. changed_hhmm
    end
    return sched_hhmm or changed_hhmm or "--:--"
end

-- 大幅遅延（30分以上）は反転バッジで強調する。
function AirLabs.delay_badge(flight)
    return flight.delay_min ~= nil and flight.delay_min >= 30
end

-- ターミナル・ゲート・手荷物の表示。「T1 / G6」「T1 / G6 / B3」
-- の形にし、欠けた項目は省く。数字だけの値には接頭辞を補い、
-- 既に接頭辞付きの値はそのまま使う。
local function prefixed(value, prefix)
    value = trim(value)
    if not value then return nil end
    if value:match("^%d") then
        return prefix .. value
    end
    return value
end

function AirLabs.terminal_gate_text(flight, direction)
    local parts = {}
    if direction == "arr" then
        parts[#parts + 1] = prefixed(flight.arr_terminal, "T")
        parts[#parts + 1] = prefixed(flight.arr_gate, "G")
        parts[#parts + 1] = prefixed(flight.arr_baggage, "B")
    else
        parts[#parts + 1] = prefixed(flight.dep_terminal, "T")
        parts[#parts + 1] = prefixed(flight.dep_gate, "G")
    end
    local kept = {}
    for _, part in ipairs(parts) do
        if part then kept[#kept + 1] = part end
    end
    return table.concat(kept, " / ")
end

-- コードシェア便の集約。同じ相手空港・同じ定刻（ターミナルが
-- あればそれも一致）の行を、運航便の1行へまとめる。運航便は
-- 他行のcs_flight_iataと一致する行を優先し、無ければ
-- コードシェアでない行、それも無ければ先頭行とする。
-- 元の一覧は変更せず、集約後の新しい一覧を返す。集約された
-- 便名は codeshare_flights に入る。
function AirLabs.aggregate_codeshares(flights, direction)
    local groups = {}
    local order = {}
    for _, flight in ipairs(flights or {}) do
        local scheduled = direction == "arr"
            and flight.arr_time or flight.dep_time
        local terminal = direction == "arr"
            and flight.arr_terminal or flight.dep_terminal
        local key
        if flight.other_iata and scheduled then
            key = flight.other_iata .. "|" .. scheduled
                .. "|" .. (terminal or "")
        else
            -- 相手空港か定刻が無い行は誤集約を避けて単独扱い。
            key = "\0" .. tostring(flight)
        end
        if not groups[key] then
            groups[key] = {}
            order[#order + 1] = key
        end
        local group = groups[key]
        group[#group + 1] = flight
    end
    local out = {}
    for _, key in ipairs(order) do
        local group = groups[key]
        local operating = nil
        -- 他行のcs_flight_iataが指す行が運航便である。
        for _, flight in ipairs(group) do
            for _, other in ipairs(group) do
                if other ~= flight
                        and other.cs_flight_iata
                        and flight.flight_iata
                        and other.cs_flight_iata
                            == flight.flight_iata then
                    operating = flight
                    break
                end
            end
            if operating then break end
        end
        if not operating then
            for _, flight in ipairs(group) do
                if not flight.codeshare then
                    operating = flight
                    break
                end
            end
        end
        operating = operating or group[1]
        local merged = {}
        for k, v in pairs(operating) do merged[k] = v end
        local cs_list = {}
        local seen = {}
        for _, flight in ipairs(group) do
            if flight ~= operating and flight.flight_iata
                    and flight.flight_iata
                        ~= operating.flight_iata
                    and not seen[flight.flight_iata] then
                seen[flight.flight_iata] = true
                cs_list[#cs_list + 1] = flight.flight_iata
            end
        end
        table.sort(cs_list)
        merged.codeshare_flights = cs_list
        merged.codeshare_count = #cs_list
        out[#out + 1] = merged
    end
    -- 代表（運航）便の実効時刻順。現在時刻基準の並べ替えは
    -- 表示時にorder_flightsで改めて行う。
    return sort_by_effective(out, direction)
end

-- 便名列の表示。集約時は「JQ16 (+他3便)」、集約OFFで
-- コードシェア便はASCIIの「(CS)」だけを付ける。
function AirLabs.flight_label(flight)
    local label = flight.flight_iata or "便名不明"
    if flight.codeshare_count and flight.codeshare_count > 0 then
        return string.format("%s (+他%d便)",
            label, flight.codeshare_count)
    end
    if flight.codeshare then
        return label .. " (CS)"
    end
    return label
end

-- 相手空港の短い都市名。国内主要空港と、関空・羽田・成田・
-- 伊丹・中部・福岡・新千歳・那覇からの主な国際線就航地を
-- 内蔵する。辞書に無い国内空港は空港データの名称から
-- 「空港」等の接尾辞を落として短くし、それも無ければ
-- IATAコードだけを表示する（省略記号で切らない）。
local SHORT_NAMES = {
    -- 国内
    KIX = "関西", ITM = "伊丹", UKB = "神戸",
    HND = "羽田", NRT = "成田", IBR = "茨城",
    NGO = "中部", NKM = "名古屋小牧", FSZ = "静岡",
    FUK = "福岡", KKJ = "北九州", HSG = "佐賀",
    NGS = "長崎", KMJ = "熊本", OIT = "大分",
    KMI = "宮崎", KOJ = "鹿児島", ASJ = "奄美",
    TNE = "種子島", KUM = "屋久島", KKX = "喜界",
    RNJ = "与論", OKE = "沖永良部", FUJ = "五島福江",
    TSJ = "対馬", IKI = "壱岐",
    CTS = "新千歳", HKD = "函館", AKJ = "旭川",
    OBO = "帯広", KUH = "釧路", MMB = "女満別",
    WKJ = "稚内", SHB = "中標津", RIS = "利尻",
    OIR = "奥尻", OKD = "札幌丘珠",
    SDJ = "仙台", AOJ = "青森", HNA = "花巻",
    AXT = "秋田", GAJ = "山形", FKS = "福島",
    KIJ = "新潟", MMJ = "松本", TOY = "富山",
    KMQ = "小松", HIJ = "広島", OKJ = "岡山",
    IZO = "出雲", UBJ = "山口宇部", TTJ = "鳥取",
    YGJ = "米子", TAK = "高松", MYJ = "松山",
    KCZ = "高知", TKS = "徳島",
    OKA = "那覇", ISG = "石垣", MMY = "宮古",
    SHI = "下地島", UEO = "久米島", KTD = "北大東",
    MMD = "南大東", TRA = "多良間", HTR = "波照間",
    OGN = "与那国",
    -- 韓国・台湾・中国・香港
    ICN = "仁川", GMP = "金浦", PUS = "釜山",
    CJU = "済州", TAE = "大邱", KWJ = "光州",
    TPE = "台北桃園", TSA = "台北松山", KHH = "高雄",
    RMQ = "台中", TNN = "台南",
    HKG = "香港", MFM = "マカオ",
    PVG = "上海浦東", SHA = "上海虹橋",
    PEK = "北京首都", PKX = "北京大興",
    CAN = "広州", SZX = "深圳", XIY = "西安",
    CKG = "重慶", CTU = "成都", TFU = "成都天府",
    HGH = "杭州", NKG = "南京", XMN = "厦門",
    DLC = "大連", SHE = "瀋陽", HRB = "ハルビン",
    TSN = "天津", WUH = "武漢", CSX = "長沙",
    KMG = "昆明", SYX = "三亜", HAK = "海口",
    TAO = "青島", YNT = "煙台", WEH = "威海",
    -- 東南アジア・南アジア
    BKK = "バンコク", DMK = "ドンムアン",
    CNX = "チェンマイ", HKT = "プーケット",
    SIN = "シンガポール", KUL = "クアラルンプール",
    PEN = "ペナン", LGK = "ランカウイ",
    MNL = "マニラ", CEB = "セブ", CRK = "クラーク",
    HAN = "ハノイ", SGN = "ホーチミン", DAD = "ダナン",
    DPS = "バリ", CGK = "ジャカルタ", SUB = "スラバヤ",
    RGN = "ヤンゴン", PNH = "プノンペン",
    VTE = "ビエンチャン", BWN = "ブルネイ",
    DEL = "デリー", BOM = "ムンバイ",
    BLR = "ベンガルール", MAA = "チェンナイ",
    HYD = "ハイデラバード", CCU = "コルカタ",
    CMB = "コロンボ", KTM = "カトマンズ",
    DAC = "ダッカ", MLE = "マレ",
    -- オセアニア・太平洋
    GUM = "グアム", SPN = "サイパン", ROR = "パラオ",
    HNL = "ホノルル", KOA = "コナ", OGG = "マウイ",
    CNS = "ケアンズ", BNE = "ブリスベン",
    SYD = "シドニー", MEL = "メルボルン",
    PER = "パース", ADL = "アデレード",
    AKL = "オークランド", CHC = "クライストチャーチ",
    NAN = "フィジー", NOU = "ヌメア", PPT = "タヒチ",
    -- 北米
    LAX = "ロサンゼルス", SFO = "サンフランシスコ",
    SEA = "シアトル", JFK = "ニューヨーク",
    EWR = "ニューアーク", ORD = "シカゴ",
    DFW = "ダラス", IAH = "ヒューストン",
    DEN = "デンバー", LAS = "ラスベガス",
    SAN = "サンディエゴ", PDX = "ポートランド",
    ANC = "アンカレッジ", YVR = "バンクーバー",
    YYZ = "トロント", YYC = "カルガリー",
    -- 欧州・中東・その他
    DOH = "ドーハ", DXB = "ドバイ", AUH = "アブダビ",
    IST = "イスタンブール", HEL = "ヘルシンキ",
    FRA = "フランクフルト", MUC = "ミュンヘン",
    ZRH = "チューリッヒ", VIE = "ウィーン",
    CDG = "パリ", LHR = "ロンドン",
    AMS = "アムステルダム", MAD = "マドリード",
    BCN = "バルセロナ", FCO = "ローマ",
    UBN = "ウランバートル", KHV = "ハバロフスク",
    VVO = "ウラジオストク",
}

-- 空港データの名称から短い形を作る。日本語名は「国際空港」
-- 「空港」を落とし、「・」があれば後半を取る。英語名は
-- "International Airport" 等の接尾辞を落とす。長すぎる
-- 場合は使わずnilを返す（省略記号で切らないため）。
local function derive_short_name(name)
    name = trim(name)
    if not name then return nil end
    local after = name:match("・(.+)$")
    if after and not after:find("[%a]") then
        name = after
    end
    name = name:gsub("国際空港$", "")
    name = name:gsub("空港$", "")
    name = name:gsub("%s*International Airport$", "")
    name = name:gsub("%s*Airport$", "")
    name = name:gsub("%s*Airfield$", "")
    name = name:gsub("%s*International$", "")
    name = trim(name)
    if not name then return nil end
    -- バイト長で大まかに絞る（日本語は1文字3バイト）。
    if #name > 24 then return nil end
    return name
end

function AirLabs.short_name(iata, fallback_name)
    local code = AirLabs.normalize_iata(iata)
    if code and SHORT_NAMES[code] then
        return SHORT_NAMES[code]
    end
    return derive_short_name(fallback_name)
end

-- 相手空港列の表示。「NRT 成田」の形に統一し、短い都市名が
-- 分からなければIATAコードだけを出す。
function AirLabs.counterpart_text(iata, fallback_name)
    local code = AirLabs.normalize_iata(iata)
        or trim(iata) or "?"
    local short = AirLabs.short_name(code, fallback_name)
    if short then
        return code .. " " .. short
    end
    return code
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
