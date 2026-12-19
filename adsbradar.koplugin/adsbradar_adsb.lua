--[[--
adsbradarのadsb.fiクライアント処理（仕様書第5章）：問い合わせURLの
構築、応答の正規化、レンジ・地上機・鮮度による
絞り込み、ラベル選択。純Luaであり、実際のHTTPSリクエストと
JSONデコードはmain.lua側に置き、ここはホスト側でテスト可能に保つ。

利用条件の再確認：adsb.fi Open Dataは個人・非商用利用のみで、
公開エンドポイントは最大1回／秒、出典表示が
必要である。本プラグインは10秒以上の間隔で取得し、画面に
出典を表示する。
--]]--

local Adsb = {}

Adsb.INTERVALS = { 10, 15, 20, 30, 60 }

local function round3(v)
    return math.floor(v * 1000 + 0.5) / 1000
end

-- 問い合わせ半径（海里）：表示レンジを換算し、丸めた中心と
-- 端の取りこぼしへの余裕を加え、APIの最大値で頭打ちにする。
function Adsb.query_radius_nm(range_km)
    local nm = math.ceil(range_km / 1.852) + 2
    if nm > 250 then nm = 250 end
    return nm
end

-- 中心座標は問い合わせ時に小数第3位（約100m）へ丸め、
-- 正確な絞り込みは端末側で行う（仕様書3.5）。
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

-- コールサインの正規化。adsb.fiはコールサインが無い機体に
-- "@@@@@@@@" のようなプレースホルダを返すことがあるため、
-- "@" と空白を取り除き、残らなければコールサイン無しとする。
-- "@@@ABC123 " のような埋め草付きも実コールサインだけを残す。
function Adsb.clean_callsign(s)
    if type(s) ~= "string" then return nil end
    s = s:gsub("[@%s]", "")
    if s == "" then return nil end
    return s
end

-- 便詳細の位置表示。既定は小数第3位（約100 m）までとし、
-- full時は第6位まで出す。行タップで切り替える（仕様書6.2）。
function Adsb.position_text(lat, lon, full)
    lat, lon = tonumber(lat), tonumber(lon)
    if lat == nil or lon == nil then return "不明" end
    if full then
        return string.format("%.6f, %.6f", lat, lon)
    end
    return string.format("%.3f, %.3f", lat, lon)
end

-- adsb.fiの生の航空機レコード1件を正規化する。位置のない
-- レコードではnilを返す（プロットしない、仕様書5.3）。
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
        callsign = Adsb.clean_callsign(raw.flight),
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
        squawk = trim(raw.squawk),
        seen_pos_s = tonumber(raw.seen_pos),
        seen_s = tonumber(raw.seen),
    }
end

-- seen_posと取得間隔から鮮度の区分を求める：
-- "fresh"、"stale"（薄く描画）、"drop"（描画しない）。
-- 閾値は仕様書5.2に従う：1.5間隔を超えたら薄く、3間隔を超えたら消す。
function Adsb.freshness(seen_pos_s, interval_s)
    if seen_pos_s == nil then return "fresh" end
    local interval = interval_s or 20
    if seen_pos_s > interval * 3 then return "drop" end
    if seen_pos_s > interval * 1.5 then return "stale" end
    return "fresh"
end

-- デコード済み応答本文（{ac = {...}}）を表示可能な
-- 航空機へ絞り込む。distance_fn(lat, lon)は正確な中心からのkmを返す。
-- opts: { range_km=, show_ground=bool, interval_s= }
-- 各結果にdist_kmとfreshnessのフィールドが付く。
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

-- ラベル3段：コールサイン（または登録番号／16進アドレス）、高度、速度。
-- 単位："ftkt"（既定）または"metric"。
function Adsb.label_lines(ac, units)
    local name = Adsb.clean_callsign(ac.callsign)
        or ac.registration or ac.hex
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
    return parts
end

-- 1行表記（選択中情報など）。
function Adsb.label_text(ac, units)
    return table.concat(Adsb.label_lines(ac, units), " ")
end

-- ラベルを付ける航空機を選ぶ（仕様書5.3）：選択中を最優先とし、
-- 次に中心に近い順、次に低高度順。衝突回避では、採用済みラベルと
-- 矩形が重なる低優先ラベルを落とす。
-- items：画面位置{ac=, x=, y=}の一覧。
-- measure_fn(lines)は3段ラベルの幅と高さを返す。項目番号をキーとする集合と、
-- 同じく項目番号をキーとするラベル矩形を返す。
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
        local lines = Adsb.label_lines(item.ac, units)
        local w, h = measure_fn(lines)
        local rect = {
            x = item.x + 14, y = item.y - math.floor(h / 2),
            w = w + 8, h = h + 4, lines = lines,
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

-- 連続失敗n回後の指数バックオフ遅延。
-- 上限付きで、通常間隔を下回らない。
function Adsb.backoff_delay(interval_s, failures)
    if failures <= 0 then return interval_s end
    local delay = interval_s * (2 ^ math.min(failures, 4))
    if delay > 300 then delay = 300 end
    return delay
end

return Adsb
