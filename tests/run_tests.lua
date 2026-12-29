-- adsbradarの純粋モジュールに対するホスト側テスト。KOReader依存なし。
-- tests/run_tests.py（lupa）経由、またはリポジトリルートから任意の
-- Lua 5.1以降のインタプリタで実行する：lua tests/run_tests.lua
-- 任意引数：サンプル.pbfタイルフィクスチャへのパス。

package.path = "adsbradar.koplugin/?.lua;" .. package.path

local Projection = require("adsbradar_projection")
local Profiles = require("adsbradar_profiles")
local Adsb = require("adsbradar_adsb")
local MVT = require("adsbradar_mvt")
local TileCache = require("adsbradar_tilecache")
local Background = require("adsbradar_background")
local History = require("adsbradar_history")
local Route = require("adsbradar_route")
local Airports = require("adsbradar_airports")
local Update = require("adsbradar_update")
local AirLabs = require("adsbradar_airlabs")
local DeviceLogic = require("adsbradar_device")

local passed, failed = 0, 0
local failures = {}

local function check(name, cond, detail)
    if cond then
        passed = passed + 1
    else
        failed = failed + 1
        failures[#failures + 1] = name
            .. (detail and (" -- " .. tostring(detail)) or "")
    end
end

local function approx(a, b, tol)
    return math.abs(a - b) <= tol
end

--------------------------------------------------------------------------
-- 投影
--------------------------------------------------------------------------

do
    -- 中心は原点へ写る。
    local x, y = Projection.forward(34.144528, 135.406139,
        34.144528, 135.406139)
    check("projection origin", x == 0 and y == 0)

    -- 真北へ1度：yは約111.19km、xは約0。
    x, y = Projection.forward(34, 135, 35, 135)
    check("projection north", approx(x, 0, 0.01)
        and approx(y, 111.19, 0.5), y)

    -- 赤道上で真東へ1度：xは約111.19、yは約0。
    x, y = Projection.forward(0, 135, 0, 136)
    check("projection east equator", approx(x, 111.19, 0.5)
        and approx(y, 0, 0.01), x)

    -- 原点からの距離は大円距離に等しい。
    local lat, lon = 34.427299, 135.244003 -- みさと天文台からRJBB
    x, y = Projection.forward(34.144528, 135.406139, lat, lon)
    local dist, bearing = Projection.distance_bearing(
        34.144528, 135.406139, lat, lon)
    check("projection radius = distance",
        approx(math.sqrt(x * x + y * y), dist, 0.01),
        math.sqrt(x * x + y * y) .. " vs " .. dist)
    check("distance Misato-KIX ~34km", approx(dist, 34, 2), dist)
    check("bearing Misato-KIX NW", bearing > 300 and bearing < 350,
        bearing)

    -- 方位の基本点。
    local _, b_north = Projection.distance_bearing(34, 135, 35, 135)
    local _, b_east = Projection.distance_bearing(0, 135, 0, 136)
    check("bearing north", approx(b_north, 0, 0.01), b_north)
    check("bearing east", approx(b_east, 90, 0.01), b_east)

    -- タイル小数座標の往復。
    local fx, fy = Projection.lonlat_to_tile_fraction(
        34.144528, 135.406139, 10)
    local lat2, lon2 = Projection.tile_fraction_to_lonlat(fx, fy, 10)
    check("tile fraction roundtrip",
        approx(lat2, 34.144528, 1e-6)
        and approx(lon2, 135.406139, 1e-6))

    -- ズーム対応。
    check("zoom 10km", Projection.zoom_for_range(10) == 11)
    check("zoom 30km", Projection.zoom_for_range(30) == 10)
    check("zoom 50km", Projection.zoom_for_range(50) == 10)
    check("zoom 100km", Projection.zoom_for_range(100) == 9)
    check("zoom 200km", Projection.zoom_for_range(200) == 8)
    check("zoom invalid", Projection.zoom_for_range(42) == nil)

    -- タイル列挙数がPhase 0と一致する（みさと天文台中心）。
    local expected = { [10] = 4, [30] = 9, [50] = 16,
        [100] = 16, [200] = 16 }
    for range_km, count in pairs(expected) do
        local tiles = Projection.tiles_for_range(
            34.144528, 135.406139, range_km)
        check("tiles " .. range_km .. "km count",
            #tiles == count, #tiles)
    end
    local all = Projection.tiles_for_ranges(
        34.144528, 135.406139, Projection.RANGES_KM)
    check("tiles union 52", #all == 52, #all)

    -- 中心タイルが含まれる。
    local cfx, cfy = Projection.lonlat_to_tile_fraction(
        34.144528, 135.406139, 11)
    local found = false
    for _, t in ipairs(Projection.tiles_for_range(
            34.144528, 135.406139, 10)) do
        if t.x == math.floor(cfx) and t.y == math.floor(cfy) then
            found = true
        end
    end
    check("center tile included", found)
end

--------------------------------------------------------------------------
-- 簡略化
--------------------------------------------------------------------------

do
    local line = { 0, 0, 10, 0, 20, 0, 30, 0 }
    local out = Projection.simplify(line, 1)
    check("simplify collinear", #out == 4, #out)

    local spike = { 0, 0, 10, 50, 20, 0 }
    out = Projection.simplify(spike, 1)
    check("simplify keeps spike", #out == 6, #out)
    out = Projection.simplify(spike, 100)
    check("simplify drops spike at large tol", #out == 4, #out)

    local two = { 0, 0, 5, 5 }
    check("simplify two points",
        #Projection.simplify(two, 1) == 4)
end

--------------------------------------------------------------------------
-- プロファイル
--------------------------------------------------------------------------

do
    check("builtins count", #Profiles.BUILTINS == 8)
    -- 組み込みプリセットの空港表記はIATAコード（IDは不変）。
    local preset_names = {}
    for _, b in ipairs(Profiles.BUILTINS) do
        preset_names[b.id] = b.name
    end
    check("preset names use IATA",
        preset_names["builtin_rjbb"]:find("（KIX）", 1, true)
            ~= nil
        and preset_names["builtin_rjoo"]:find("（ITM）", 1, true)
            ~= nil
        and preset_names["builtin_rjtt"]:find("（HND）", 1, true)
            ~= nil
        and preset_names["builtin_rjaa"]:find("（NRT）", 1, true)
            ~= nil
        and preset_names["builtin_rjff"]:find("（FUK）", 1, true)
            ~= nil
        and preset_names["builtin_roah"]:find("（OKA）", 1, true)
            ~= nil
        and preset_names["builtin_rjbb"]:find("RJBB", 1, true)
            == nil)
    local roah
    for _, b in ipairs(Profiles.BUILTINS) do
        if b.id == "builtin_roah" then roah = b end
    end
    check("ROAH coordinate is CSV value",
        roah.lat == 26.192437 and roah.lon == 127.639804)

    local p, err = Profiles.validate(" テスト ", "34.5", "135.5", "50")
    check("validate ok", p ~= nil and p.name == "テスト"
        and p.lat == 34.5 and p.default_range_km == 50, err)
    check("validate empty name",
        Profiles.validate("  ", 34, 135, 50) == nil)
    check("validate lat range",
        Profiles.validate("x", 91, 135, 50) == nil)
    check("validate lon range",
        Profiles.validate("x", 34, 181, 50) == nil)
    check("validate non-numeric",
        Profiles.validate("x", "abc", 135, 50) == nil)
    check("validate range set",
        Profiles.validate("x", 34, 135, 42) == nil)
    check("validate negative coords ok",
        Profiles.validate("x", -33.9, -70.6, 30) ~= nil)

    -- 日本語とユーザー作成プロファイルを含む状態の符号化／復号の往復。
    local state = Profiles.empty_state()
    state.current_id = "user_1"
    state.range_overrides["builtin_rjbb"] = 30
    state.user_profiles[1] = {
        id = "user_1", name = "自宅周辺", lat = 34.123456,
        lon = 135.654321, default_range_km = 10, kind = "user",
    }
    local text = Profiles.encode_state(state)
    local back, derr = Profiles.decode_state(text)
    check("state roundtrip", back ~= nil, derr)
    if back then
        check("state current", back.current_id == "user_1")
        check("state override",
            back.range_overrides["builtin_rjbb"] == 30)
        check("state user profile",
            #back.user_profiles == 1
            and back.user_profiles[1].name == "自宅周辺"
            and approx(back.user_profiles[1].lat, 34.123456, 1e-9))
        local all = Profiles.all(back)
        check("all profiles count", #all == 9, #all)
        local rjbb = Profiles.find(back, "builtin_rjbb")
        check("override applied", rjbb.default_range_km == 30)
    end

    -- 破損入力は拒否し、黙って修復しない。
    check("corrupt json rejected",
        Profiles.decode_state("{not json") == nil)
    check("corrupt profile rejected", Profiles.decode_state(
        '{"profiles":[{"id":"u","name":"x","lat":999,'
        .. '"lon":0,"default_range_km":50}]}') == nil)
    check("empty state decodes",
        Profiles.decode_state("{}") ~= nil)

    -- JSONコーデックの細部。
    local v = Profiles.json_decode(
        '{"a":[1,2.5,"x\\n\\u7a7a"],"b":true,"c":null}')
    check("json decode", v.a[1] == 1 and v.a[2] == 2.5
        and v.a[3] == "x\n空" and v.b == true and v.c == nil)
    check("json trailing rejected",
        Profiles.json_decode("{} extra") == nil)
end

--------------------------------------------------------------------------
-- 航空機データ
--------------------------------------------------------------------------

do
    check("radius 10km", Adsb.query_radius_nm(10) == 8)
    check("radius 50km", Adsb.query_radius_nm(50) == 29)
    check("radius 200km", Adsb.query_radius_nm(200) == 110)
    local url = Adsb.build_url(34.144528, 135.406139, 50)
    check("url rounds coords",
        url == "https://opendata.adsb.fi/api/v3/lat/34.145"
            .. "/lon/135.406/dist/29", url)

    check("normalize no position",
        Adsb.normalize({ hex = "abc" }) == nil)
    local ac = Adsb.normalize({
        hex = "86abcd", flight = " JAL123 ", r = "JA123J",
        t = "B738", lat = 34.5, lon = 135.5, alt_baro = 35000,
        gs = 450.4, track = 90, seen_pos = 2,
    })
    check("normalize ok", ac.callsign == "JAL123"
        and ac.alt_ft == 35000 and not ac.ground)
    local gnd = Adsb.normalize({
        hex = "x", lat = 1, lon = 2, alt_baro = "ground",
    })
    check("normalize ground", gnd.ground and gnd.alt_ft == nil)

    check("freshness fresh", Adsb.freshness(10, 20) == "fresh")
    check("freshness stale", Adsb.freshness(40, 20) == "stale")
    check("freshness drop", Adsb.freshness(61, 20) == "drop")
    check("freshness nil", Adsb.freshness(nil, 20) == "fresh")

    local body = { ac = {
        { hex = "near", flight = "NEAR1", lat = 34.2, lon = 135.4,
          alt_baro = 10000, gs = 300, seen_pos = 1 },
        { hex = "far", flight = "FAR1", lat = 36.0, lon = 135.4,
          alt_baro = 10000, gs = 300, seen_pos = 1 },
        { hex = "gnd", flight = "GND1", lat = 34.15, lon = 135.41,
          alt_baro = "ground", seen_pos = 1 },
        { hex = "old", flight = "OLD1", lat = 34.2, lon = 135.4,
          alt_baro = 10000, seen_pos = 500 },
        { hex = "nopos", flight = "NOPOS" },
    } }
    local function dist(lat, lon)
        local d = Projection.distance_bearing(
            34.144528, 135.406139, lat, lon)
        return d
    end
    local list = Adsb.filter(body, dist, {
        range_km = 50, show_ground = true, interval_s = 20,
    })
    check("filter count with ground", #list == 2, #list)
    list = Adsb.filter(body, dist, {
        range_km = 50, show_ground = false, interval_s = 20,
    })
    check("filter count without ground", #list == 1, #list)
    check("filter empty body",
        #Adsb.filter({}, dist, { range_km = 50 }) == 0)

    check("label FL", Adsb.label_text(ac, "ftkt")
        == "JAL123 FL350 450kt", Adsb.label_text(ac, "ftkt"))
    check("label metric", Adsb.label_text(ac, "metric")
        == "JAL123 10668m 834km/h", Adsb.label_text(ac, "metric"))
    check("label ground",
        Adsb.label_text(gnd, "ftkt") == "x GND")

    -- ラベル優先順位：選択中＞近距離＞低高度。衝突する
    -- 低優先ラベルは落とさず、空き位置へオフセットする。
    local items = {
        { ac = { hex = "a", callsign = "A", dist_km = 40,
                 alt_ft = 30000 }, x = 100, y = 100 },
        { ac = { hex = "b", callsign = "B", dist_km = 5,
                 alt_ft = 30000 }, x = 400, y = 100 },
        { ac = { hex = "c", callsign = "C", dist_km = 5,
                 alt_ft = 10000 }, x = 700, y = 100 },
        { ac = { hex = "d", callsign = "D", dist_km = 6,
                 alt_ft = 10000, gs_kt = 250 }, x = 405, y = 100 },
    }
    local function measure(text) return #text * 10, 20 end
    local chosen = Adsb.select_labels(items, 2, nil, "ftkt", measure)
    check("labels max + priority", chosen[3] and chosen[2]
        and not chosen[1] and not chosen[4])
    chosen = Adsb.select_labels(items, 2, "a", "ftkt", measure)
    check("labels selected first", chosen[1] and chosen[3])
    local rects
    chosen, rects = Adsb.select_labels(items, 20, nil, "ftkt",
        measure)
    check("labels collision offset not dropped",
        chosen[2] and chosen[4]
        and rects[4].leader == true
        and rects[2].leader == false,
        "d offsets from b")
    -- オフセット後も矩形同士は重ならず、3段の内容は保たれる。
    local overlap = rects[2].x < rects[4].x + rects[4].w
        and rects[4].x < rects[2].x + rects[2].w
        and rects[2].y < rects[4].y + rects[4].h
        and rects[4].y < rects[2].y + rects[2].h
    check("labels offset rects disjoint", not overlap)
    check("labels keep three lines",
        #rects[4].lines == 3 and rects[4].lines[1] == "D")
    -- 引き出し線の接続点はラベル矩形の辺上にある。
    check("leader anchor on rect edge",
        rects[4].anchor_x >= rects[4].x
        and rects[4].anchor_x <= rects[4].x + rects[4].w
        and rects[4].anchor_y >= rects[4].y
        and rects[4].anchor_y <= rects[4].y + rects[4].h)
    -- 衝突しないラベルは既定位置のままで引き出し線を持たない。
    check("non-colliding label stays",
        rects[3].leader == false
        and rects[3].x == items[3].x + 14)
    -- boundsの外へは配置しない。狭いboundsでは入る分だけ付く。
    local bchosen, brects = Adsb.place_labels(items, 20, nil,
        "ftkt", measure, { x = 390, y = 80, w = 80, h = 60 })
    local inside = true
    for _, rect in pairs(brects) do
        if rect.x < 390 or rect.y < 80
                or rect.x + rect.w > 470
                or rect.y + rect.h > 140 then
            inside = false
        end
    end
    check("labels respect bounds", inside and bchosen[2])
    -- 密集エリア：同一地点付近の12機でも候補探索で
    -- 重ならずに配置でき、オフセット分は引き出し線を持つ。
    local dense_items = {}
    for i = 1, 12 do
        dense_items[i] = {
            ac = { hex = "dense" .. i,
                callsign = "DENSE" .. i,
                dist_km = 10 + i, alt_ft = 5000,
                gs_kt = 250 },
            x = 500 + i * 3, y = 500,
        }
    end
    local function measure3(lines)
        return 80, 18 * #lines
    end
    local dchosen, drects = Adsb.place_labels(
        dense_items, 20, nil, "ftkt", measure3,
        { x = 0, y = 0, w = 1088, h = 900 })
    local placed_count, leader_count = 0, 0
    local dense_list = {}
    for i = 1, 12 do
        if dchosen[i] then
            placed_count = placed_count + 1
            dense_list[#dense_list + 1] = drects[i]
            if drects[i].leader then
                leader_count = leader_count + 1
            end
        end
    end
    local dense_overlap = false
    for i = 1, #dense_list do
        for j = i + 1, #dense_list do
            local a, b = dense_list[i], dense_list[j]
            if a.x < b.x + b.w and b.x < a.x + a.w
                    and a.y < b.y + b.h
                    and b.y < a.y + a.h then
                dense_overlap = true
            end
        end
    end
    check("dense labels placed without overlap",
        placed_count >= 10 and leader_count >= 8
        and not dense_overlap,
        placed_count .. " placed, "
            .. leader_count .. " leaders")
    -- レンジ数値は北東45度の軸上にある。
    local lx, ly = Adsb.ring_label_point(500, 500, 200)
    check("ring label on NE axis",
        lx > 500 and ly < 500
        and math.abs((lx - 500) - (500 - ly)) <= 1
        and math.abs(math.sqrt((lx - 500) ^ 2
            + (500 - ly) ^ 2) - 200) <= 1,
        lx .. "," .. ly)

    check("backoff", Adsb.backoff_delay(20, 0) == 20
        and Adsb.backoff_delay(20, 1) == 40
        and Adsb.backoff_delay(20, 10) == 300)
end

--------------------------------------------------------------------------
-- タイルキャッシュ
--------------------------------------------------------------------------

do
    check("keep WA sea", TileCache.keep_feature("WA",
        { vt_code = 5101 }))
    check("keep WA lake", TileCache.keep_feature("WA",
        { vt_code = 5231 }))
    check("drop WA river polygon", not TileCache.keep_feature(
        "WA", { vt_code = 5201 }))
    check("keep road national", TileCache.keep_feature("RdCL",
        { vt_code = 2701, rdctg = "国道" }))
    check("drop road municipal", not TileCache.keep_feature(
        "RdCL", { vt_code = 2701, rdctg = "市区町村道等" }))
    check("keep admin", TileCache.keep_feature("AdmBdry",
        { vt_code = 1211 }))
    check("drop anno", not TileCache.keep_feature("Anno",
        { vt_code = 1402 }))

    local features = {
        { layer = "WA", vt_code = 5101, paths = {
            { closed = true, pts = { 0, 0, 100, 0, 100, 100 } },
            { closed = true, pts = { 10, 10, 20, 10, 20, 20 } },
        } },
        { layer = "RdCL", vt_code = 2701, paths = {
            { closed = false, pts = { -10, 20, 30, 40 } },
        } },
    }
    local text = TileCache.encode(features, '"etag123"', 1234567)
    local back, meta = TileCache.decode(text)
    check("tilecache roundtrip", back ~= nil and #back == 2
        and back[1].layer == "WA" and #back[1].paths == 2
        and back[1].paths[1].closed
        and back[2].paths[1].pts[1] == -10, meta)
    check("tilecache meta", meta.etag == '"etag123"'
        and meta.fetched == 1234567)
    local corrupted = text:gsub("100 100", "101 100")
    check("tilecache checksum catches corruption",
        TileCache.decode(corrupted) == nil)
    local empty = TileCache.encode({}, nil, 0)
    local empty_back, empty_meta = TileCache.decode(empty)
    check("tilecache empty", empty_back ~= nil
        and #empty_back == 0 and empty_meta.etag == nil)
end

--------------------------------------------------------------------------
-- 背景スパン／LRU
--------------------------------------------------------------------------

do
    local spans = {
        { y = 10, x = 0, w = 50, g = 12 },
        { y = 10, x = 40, w = 50, g = 12 },
        { y = 10, x = 200, w = 10, g = 4 },
        { y = 11, x = 0, w = 10, g = 12 },
    }
    local merged = Background.merge_spans(spans)
    check("span merge", #merged == 3 and merged[1].w == 90,
        #merged)

    local key = Background.key(
        { id = "builtin_misato", lat = 34.144528, lon = 135.406139 },
        50, "WA---", 900)
    local text = Background.encode(key, 900, merged, 999)
    local back, meta = Background.decode(text)
    check("background roundtrip", back ~= nil and #back == 3
        and meta.key == key and meta.size == 900)
    check("background bad header",
        Background.decode("nope") == nil)
    check("background filename stable",
        Background.file_name(key) == Background.file_name(key)
        and Background.file_name(key):match("^bg_%x+%.adbg$") ~= nil)

    local entries = {}
    local evicted
    for i = 1, 12 do
        entries, evicted = Background.index_touch(
            entries, "bg_" .. i .. ".adbg", "k" .. i, i, 10)
    end
    check("lru cap", #entries == 10 and entries[1].file == "bg_3.adbg")
    entries, evicted = Background.index_touch(
        entries, "bg_5.adbg", "k5", 100, 10)
    check("lru touch moves to end",
        entries[#entries].file == "bg_5.adbg" and #entries == 10)
    local idx_text = Background.index_encode(entries)
    local idx_back = Background.index_decode(idx_text)
    check("index roundtrip", #idx_back == #entries
        and idx_back[1].file == entries[1].file)
end

--------------------------------------------------------------------------
-- Phase 0フィクスチャタイルに対するMVTデコード（任意）
--------------------------------------------------------------------------

do
    local fixture = (arg and arg[1])
        or "phase0/tiles/10_897_407.pbf"
    local f = io.open(fixture, "rb")
    if not f then
        print("SKIP: fixture tile not present: " .. fixture)
    else
        local data = f:read("*a")
        f:close()
        local layers, present = MVT.decode(
            data, TileCache.WANTED_LAYERS)
        local present_set = {}
        for _, name in ipairs(present) do
            present_set[name] = true
        end
        check("mvt layers present", present_set.WA
            and present_set.RdCL and present_set.AdmBdry)
        check("mvt no Cstline at z10", not present_set.Cstline)
        local features = TileCache.extract(layers,
            Projection.tolerance_for_zoom(10), Projection.simplify)
        check("mvt extract nonempty", #features > 100, #features)
        local points = 0
        for _, feat in ipairs(features) do
            for _, path in ipairs(feat.paths) do
                points = points + #path.pts / 2
            end
        end
        for _, feat in ipairs(features) do
            if feat.layer == "WA" then
                check("extract WA codes only kept",
                    (feat.vt_code >= 5100 and feat.vt_code < 5200)
                    or feat.vt_code == 5231
                    or feat.vt_code == 5233
                    or feat.vt_code == 5242, feat.vt_code)
                break
            end
        end
        check("mvt extract points sane",
            points > 1000 and points < 100000, points)
        -- 実際に抽出したジオメトリのキャッシュ往復。
        local text = TileCache.encode(features, '"x"', 1)
        local back = TileCache.decode(text)
        check("mvt cache roundtrip", back ~= nil
            and #back == #features)
    end
end


--------------------------------------------------------------------------
-- 受信履歴（Phase 2）
--------------------------------------------------------------------------

do
    local h = History.new({ max_points = 3, max_age_s = 100,
        vanish_s = 50, max_aircraft = 2 })
    check("history append", h:append("aaa",
        { t = 1000, alt_ft = 10000, gs_kt = 300 }))
    check("history append dup rejected", not h:append("aaa",
        { t = 1000, alt_ft = 10100 }))
    h:append("aaa", { t = 1020, alt_ft = 11000 })
    h:append("aaa", { t = 1040, alt_ft = 12000 })
    h:append("aaa", { t = 1060, alt_ft = 13000 })
    check("history max points", #h:points("aaa") == 3,
        #h:points("aaa"))
    check("history oldest dropped",
        h:points("aaa")[1].t == 1020)
    -- 最大保持時間で古い標本が落ちる。
    h:append("aaa", { t = 1200, alt_ft = 14000 })
    check("history max age", #h:points("aaa") == 1
        and h:points("aaa")[1].t == 1200)
    -- 消失した機体は除去され、選択中は残る。
    h:append("bbb", { t = 1200, alt_ft = 5000 })
    h:prune(1300, "bbb")
    check("history prune vanished", #h:points("aaa") == 0)
    check("history prune keeps selected",
        #h:points("bbb") >= 1)
    -- 追跡上限では最も古い機体が落ちる。
    local h2 = History.new({ max_aircraft = 2 })
    h2:append("a", { t = 1, alt_ft = 1 })
    h2:append("b", { t = 2, alt_ft = 1 })
    h2:append("c", { t = 3, alt_ft = 1 })
    check("history aircraft cap", h2.count_aircraft == 2
        and #h2:points("a") == 0 and #h2:points("c") == 1)
    -- スパークライン：欠測で線が分かれ、補間しない。
    local pts = {
        { t = 0, alt_ft = 10000 }, { t = 20, alt_ft = 11000 },
        { t = 200, alt_ft = 9000 }, { t = 220, alt_ft = 9500 },
    }
    local spark = History.sparkline(pts, 101, 51, 40)
    check("sparkline gap splits", #spark.segments == 2,
        #spark.segments)
    check("sparkline minmax", spark.min_alt == 9000
        and spark.max_alt == 11000)
    -- Y軸には高度幅の10%の余白が上下に付く（軸8800〜11200）。
    check("sparkline axis padding",
        spark.axis_min == 8800 and spark.axis_max == 11200,
        tostring(spark.axis_min) .. "/" .. tostring(spark.axis_max))
    check("sparkline scaling",
        spark.segments[1][1].x == 0
        and spark.segments[2][2].x == 100
        and spark.segments[1][2].y == 4
        and spark.segments[2][1].y == 46)
    -- 最高・最低点は上下枠（y=0／y=h-1）に張り付かない。
    check("sparkline off frame edges",
        spark.segments[1][2].y > 0
        and spark.segments[2][1].y < 50)
    -- 高度幅が小さい場合は軸の幅を最低1000 ft確保する。
    local narrow = History.sparkline({
        { t = 0, alt_ft = 7475 }, { t = 60, alt_ft = 7575 },
    }, 101, 51, 120)
    check("sparkline min axis span",
        narrow.axis_max - narrow.axis_min == 1000
        and narrow.axis_min == 7025
        and narrow.axis_max == 8025,
        tostring(narrow.axis_min) .. "/" .. tostring(narrow.axis_max))
    check("sparkline narrow off edges",
        narrow.segments[1][1].y < 50
        and narrow.segments[1][2].y > 0)
    local empty = History.sparkline(
        { { t = 0 }, { t = 20 } }, 100, 50, 40)
    check("sparkline no altitude", #empty.segments == 0)
    local flat = History.sparkline(
        { { t = 0, alt_ft = 5000 }, { t = 20, alt_ft = 5000 } },
        100, 51, 40)
    check("sparkline flat centered",
        flat.segments[1][1].y == 25, flat.segments[1][1].y)
end

--------------------------------------------------------------------------
-- adsbdb推定経路の解析（Phase 2）
--------------------------------------------------------------------------

do
    check("route url", Route.build_url("ANA123")
        == "https://api.adsbdb.com/v0/callsign/ANA123")
    check("route url trims", Route.build_url(" JAL456 ")
        == "https://api.adsbdb.com/v0/callsign/JAL456")
    check("route url rejects blank", Route.build_url("  ") == nil
        and Route.build_url(nil) == nil)
    local decoded = Profiles.json_decode(
        '{"response":{"flightroute":{'
        .. '"callsign":"ANA123",'
        .. '"airline":{"name":"All Nippon Airways"},'
        .. '"origin":{"iata_code":"HND","icao_code":"RJTT",'
        .. '"name":"Tokyo Haneda","municipality":"Tokyo"},'
        .. '"destination":{"iata_code":"KIX",'
        .. '"icao_code":"RJBB","name":"Kansai",'
        .. '"municipality":"Izumisano"}}}}')
    local route = Route.parse(decoded)
    check("route parse", route ~= nil
        and route.origin.icao == "RJTT"
        and route.destination.iata == "KIX"
        and route.airline == "All Nippon Airways")
    -- 4文字レターコードは表示しない。
    -- 形式は空港タブと統一した「IATAコード 短い都市名」。
    check("route airport short text",
        Route.airport_short_text(route.origin, AirLabs.short_name)
            == "HND 羽田",
        Route.airport_short_text(route.origin, AirLabs.short_name))
    check("route airport short text pvg kix",
        Route.airport_short_text({
            iata = "PVG",
            name = "Shanghai Pudong International Airport",
            municipality = "Shanghai",
        }, AirLabs.short_name) == "PVG 上海浦東"
        and Route.airport_short_text(route.destination,
            AirLabs.short_name) == "KIX 関西")
    -- 短い都市名が得られなければ空港名をそのまま付け、
    -- 省略記号では切らない。
    check("route airport short fallback name",
        Route.airport_short_text({
            iata = "XYZ",
            name = "Some Very Long International Airport Name",
        }, AirLabs.short_name)
            == "XYZ Some Very Long International Airport Name")
    check("route airport short no icao",
        Route.airport_short_text({ icao = "RJTT" },
            AirLabs.short_name) == "不明"
        and Route.airport_short_text(nil,
            AirLabs.short_name) == "不明"
        and Route.airport_short_text({ iata = "XYZ" },
            AirLabs.short_name) == "XYZ")
    -- 近傍推定の行用「出発IATA → 到着IATA」。
    check("route iata pair", Route.iata_pair_text(route)
        == "HND → KIX", Route.iata_pair_text(route))
    check("route iata pair partial",
        Route.iata_pair_text({
            origin = { iata = "HND" }, destination = {},
        }) == "HND → —"
        and Route.iata_pair_text({
            origin = {}, destination = { iata = "KIX" },
        }) == "— → KIX")
    check("route iata pair none",
        Route.iata_pair_text(nil) == nil
        and Route.iata_pair_text({}) == nil
        and Route.iata_pair_text({
            origin = { icao = "RJTT" },
            destination = { icao = "RJBB" },
        }) == nil)
    -- 非ブロッキング照会用のHTTP応答解析。
    local code, body, headers, complete = Route.parse_http(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
        .. "Content-Length: 2\r\n\r\n{}")
    check("http content-length", code == 200 and body == "{}"
        and headers["content-type"] == "application/json"
        and complete == true)
    local _, body2, _, complete2 = Route.parse_http(
        "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n{}")
    check("http incomplete", body2 == nil
        and complete2 == false)
    local _, body3, _, complete3 = Route.parse_http(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
        .. "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n")
    check("http chunked", body3 == "Wikipedia"
        and complete3 == true, body3)
    local _, _, _, complete4 = Route.parse_http(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
        .. "4\r\nWiki\r\n")
    check("http chunked incomplete", complete4 == false)
    check("http garbage", Route.parse_http("hello") == nil
        and Route.parse_http(nil) == nil)
    local unknown = Profiles.json_decode(
        '{"response":"unknown callsign"}')
    check("route unknown callsign", Route.parse(unknown) == nil)
    check("route garbage", Route.parse(nil) == nil
        and Route.parse({}) == nil
        and Route.parse({ response = {} }) == nil)
    -- スコークの正規化。
    local ac = Adsb.normalize({ hex = "abc", lat = 34, lon = 135,
        squawk = "1200" })
    check("squawk normalized", ac.squawk == "1200")
end

--------------------------------------------------------------------------
-- 空港・滑走路オーバーレイ（Phase 3）
--------------------------------------------------------------------------

do
    local decoded = Profiles.json_decode(
        '{"meta":{"source":"OurAirports",'
        .. '"generated_at":"2026-12-19","country":"JP"},'
        .. '"airports":['
        .. '{"ident":"RJBB","name":"Kansai International",'
        .. '"type":"large_airport","lat":34.427299,'
        .. '"lon":135.244003,"iata":"KIX",'
        .. '"municipality":"Izumisano"},'
        .. '{"ident":"RJOO","name":"Osaka Itami",'
        .. '"type":"large_airport","lat":34.780853,'
        .. '"lon":135.440829,"iata":"ITM",'
        .. '"municipality":"Toyonaka"},'
        .. '{"ident":"RJZZ","name":"Small Field",'
        .. '"type":"small_airport","lat":34.16,"lon":135.41,'
        .. '"iata":"","municipality":"Kimino"},'
        .. '{"ident":"RJXX","name":"Heliport",'
        .. '"type":"heliport","lat":34.5,"lon":135.5},'
        .. '{"ident":"RJYY","name":"Bad Coord",'
        .. '"type":"small_airport","lat":999,"lon":135.5},'
        .. '{"ident":"RJBB","name":"Duplicate",'
        .. '"type":"small_airport","lat":34.4,"lon":135.2}'
        .. '],"runways":['
        .. '{"airport":"RJBB","le":"06R","he":"24L",'
        .. '"le_lat":34.42,"le_lon":135.23,'
        .. '"he_lat":34.435,"he_lon":135.258,'
        .. '"length_ft":9843,"closed":false},'
        .. '{"airport":"RJBB","le":"06L","he":"24R",'
        .. '"le_lat":34.41,"le_lon":135.22,'
        .. '"he_lat":34.425,"he_lon":135.248,'
        .. '"length_ft":5000,"closed":true},'
        .. '{"airport":"RJZZ","le":"09","he":"27",'
        .. '"le_lat":null,"le_lon":null,'
        .. '"he_lat":null,"he_lon":null,'
        .. '"length_ft":2000,"closed":false},'
        .. '{"airport":"XXXX","le":"01","he":"19",'
        .. '"le_lat":34.0,"le_lon":135.0,'
        .. '"he_lat":34.01,"he_lon":135.01,"closed":false}'
        .. ']}')
    local data, err = Airports.parse(decoded)
    check("airports parse", data ~= nil, err)
    check("airports parse filters invalid",
        #data.airports == 3, #data.airports)
    check("airports meta", data.meta.generated_at == "2026-12-19")
    check("airports runways closed excluded",
        #data.runways_by_ident.RJBB == 1)
    check("airports runways no endpoints excluded",
        data.runways_by_ident.RJZZ == nil)
    check("airports parse garbage",
        Airports.parse(nil) == nil
        and Airports.parse({}) == nil
        and Airports.parse({ airports = {} }) == nil
        and Airports.parse("text") == nil)
    -- 表示方式（仕様書4.6）。
    check("airport mode code", Airports.display_mode(50) == "code"
        and Airports.display_mode(200) == "code")
    check("airport mode name", Airports.display_mode(30) == "name")
    check("airport mode runway",
        Airports.display_mode(10) == "runway")
    check("airport label code iata",
        Airports.label_text(data.airports[1], "code") == "KIX")
    check("airport label code fallback ident",
        Airports.label_text(data.airports[3], "code") == "RJZZ")
    check("airport label name",
        Airports.label_text(data.airports[1], "name")
            == "Kansai International")
    -- みさと天文台中心からの表示対象。
    local function dist_from_misato(lat, lon)
        local dist = Projection.distance_bearing(
            34.144528, 135.406139, lat, lon)
        return dist
    end
    local at50 = Airports.visible(data, 50, dist_from_misato)
    check("airports visible 50km", #at50 == 2, #at50)
    check("airports visible sorted large first",
        at50[1].airport.ident == "RJBB"
        and at50[1].label == "KIX"
        and at50[1].label_allowed)
    local at10 = Airports.visible(data, 10, dist_from_misato)
    check("airports visible 10km", #at10 == 1
        and at10[1].airport.ident == "RJZZ"
        and at10[1].mode == "runway"
        and at10[1].runways == nil)
    -- 関空中心10kmでは滑走路が付く。
    local function dist_from_kix(lat, lon)
        local dist = Projection.distance_bearing(
            34.427299, 135.244003, lat, lon)
        return dist
    end
    local kix10 = Airports.visible(data, 10, dist_from_kix)
    check("airports runway attached", #kix10 == 1
        and kix10[1].runways ~= nil
        and #kix10[1].runways == 1)
    -- 線分の円クリップ。
    local x1, y1, x2, y2 = Airports.clip_segment_circle(
        -20, 0, 20, 0, 10)
    check("clip segment diameter",
        x1 == -10 and x2 == 10 and y1 == 0 and y2 == 0)
    check("clip segment outside",
        Airports.clip_segment_circle(20, 20, 30, 30, 10) == nil)
    local ix1, _, ix2 = Airports.clip_segment_circle(
        -5, 0, 5, 0, 10)
    check("clip segment inside", ix1 == -5 and ix2 == 5)
end

--------------------------------------------------------------------------
-- 自己更新の版比較とリリース解析（Phase 3）
--------------------------------------------------------------------------

do
    check("version compare newer",
        Update.compare_versions("v0.3.1", "0.3.0") == 1
        and Update.is_newer("v0.3.1", "0.3.0"))
    check("version compare equal",
        Update.compare_versions("v0.3.0", "0.3.0") == 0
        and not Update.is_newer("0.3.0", "v0.3.0"))
    check("version compare older",
        Update.compare_versions("0.2.9", "0.3.0") == -1)
    check("version compare lengths",
        Update.compare_versions("1.0", "0.9.9") == 1
        and Update.compare_versions("0.3", "0.3.0") == 0)
    local release = Update.parse_release(Profiles.json_decode(
        '{"tag_name":"v0.3.1","name":"Phase 3",'
        .. '"body":"## 変更\\n- 空港表示\\n- [詳細](https://x)",'
        .. '"zipball_url":"https://api.github.com/zipball",'
        .. '"assets":['
        .. '{"name":"other.zip",'
        .. '"browser_download_url":"https://x/other.zip",'
        .. '"size":10},'
        .. '{"name":"adsbradar-v0.3.1.zip",'
        .. '"browser_download_url":"https://x/adsbradar.zip",'
        .. '"size":12345}]}'))
    check("release parse asset preferred", release ~= nil
        and release.tag == "v0.3.1"
        and release.asset_name == "adsbradar-v0.3.1.zip"
        and release.asset_url == "https://x/adsbradar.zip"
        and release.asset_size == 12345)
    local zipball = Update.parse_release(Profiles.json_decode(
        '{"tag_name":"v0.4.0","assets":[],'
        .. '"zipball_url":"https://api.github.com/zipball"}'))
    check("release parse zipball fallback", zipball ~= nil
        and zipball.asset_url == "https://api.github.com/zipball"
        and zipball.asset_size == nil)
    check("release parse garbage",
        Update.parse_release(nil) == nil
        and Update.parse_release({}) == nil
        and Update.parse_release({ tag_name = "" }) == nil)
    local notes = Update.summarize_notes(release.notes)
    check("release notes summary", notes ~= nil
        and notes:find("変更", 1, true) ~= nil
        and notes:find("・空港表示", 1, true) ~= nil
        and notes:find("詳細", 1, true) ~= nil
        and not notes:find("https://x", 1, true), notes)
    check("release notes empty",
        Update.summarize_notes(nil) == nil
        and Update.summarize_notes("") == nil
        and Update.summarize_notes("\n\n") == nil)
    -- 自己更新の対象フォルダは実行中コードの場所から導出する。
    -- 標準と違うフォルダ名・配置場所でも実配置先を返す。
    local fallback = "/mnt/us/koreader/plugins/adsbradar.koplugin"
    check("plugin dir absolute custom name",
        Update.plugin_dir_from_source(
            "@/mnt/us/koreader/plugins/custom-name.koplugin/main.lua",
            fallback, "/mnt/us/koreader")
            == "/mnt/us/koreader/plugins/custom-name.koplugin")
    check("plugin dir absolute elsewhere",
        Update.plugin_dir_from_source(
            "@/mnt/us/extra/adsb.koplugin/main.lua",
            fallback, "/mnt/us/koreader")
            == "/mnt/us/extra/adsb.koplugin")
    check("plugin dir relative with base",
        Update.plugin_dir_from_source(
            "@plugins/custom-name.koplugin/main.lua",
            fallback, "/mnt/us/koreader")
            == "/mnt/us/koreader/plugins/custom-name.koplugin")
    check("plugin dir dot relative with base",
        Update.plugin_dir_from_source(
            "@./plugins/custom-name.koplugin/main.lua",
            fallback, "/mnt/us/koreader/")
            == "/mnt/us/koreader/plugins/custom-name.koplugin")
    check("plugin dir relative without base",
        Update.plugin_dir_from_source(
            "@plugins/custom-name.koplugin/main.lua",
            fallback, nil)
            == "plugins/custom-name.koplugin")
    check("plugin dir missing source fallback",
        Update.plugin_dir_from_source(nil, fallback,
            "/mnt/us/koreader") == fallback
        and Update.plugin_dir_from_source("", fallback,
            "/mnt/us/koreader") == fallback
        and Update.plugin_dir_from_source("[string \"x\"]",
            fallback, "/mnt/us/koreader") == fallback
        and Update.plugin_dir_from_source("@main.lua",
            fallback, "/mnt/us/koreader") == fallback)
end

--------------------------------------------------------------------------
-- キャッシュ概算・追い出し・背景キー分解（Phase 3）
--------------------------------------------------------------------------

do
    local tiles = {
        { z = 10, x = 1, y = 1 }, { z = 10, x = 1, y = 2 },
        { z = 8, x = 1, y = 1 },
    }
    local est, uncached = TileCache.estimate_bytes(tiles,
        function(t) return t.z == 8 end)
    check("estimate uncached only", uncached == 2
        and est == 2 * 51 * 1024, est)
    local est0, uncached0 = TileCache.estimate_bytes(tiles,
        function() return true end)
    check("estimate all cached", est0 == 0 and uncached0 == 0)
    -- 追い出し：古い順、保護対象は残す。
    local entries = {
        { name = "a.adst", bytes = 60, fetched = 100 },
        { name = "b.adst", bytes = 60, fetched = 200 },
        { name = "c.adst", bytes = 60, fetched = 300 },
    }
    local evict, freed = TileCache.plan_eviction(
        entries, 100, nil)
    check("eviction oldest first", #evict == 2
        and evict[1] == "a.adst" and evict[2] == "b.adst"
        and freed == 120)
    local evict2 = TileCache.plan_eviction(
        entries, 100, { ["a.adst"] = true })
    check("eviction protects", #evict2 == 2
        and evict2[1] == "b.adst" and evict2[2] == "c.adst")
    local evict3, freed3 = TileCache.plan_eviction(
        entries, 1000, nil)
    check("eviction under cap", #evict3 == 0 and freed3 == 0)
    check("tile cap 100MB",
        TileCache.CAP_BYTES == 100 * 1024 * 1024)
    -- 背景キーの分解。
    local key = Background.key(
        { id = "builtin_misato", lat = 34.144528,
          lon = 135.406139 }, 50, "WADLR", 760)
    local parsed = Background.parse_key(key)
    check("background key parse", parsed ~= nil
        and parsed.profile_id == "builtin_misato"
        and parsed.range_km == 50
        and parsed.layer_sig == "WADLR"
        and parsed.size_px == 760)
    check("background key parse garbage",
        Background.parse_key("nonsense") == nil
        and Background.parse_key(nil) == nil)
end


--------------------------------------------------------------------------
-- コールサインのプレースホルダ正規化
--------------------------------------------------------------------------

do
    check("callsign placeholder only",
        Adsb.clean_callsign("@@@@@@@@") == nil)
    check("callsign padded placeholder",
        Adsb.clean_callsign("@@@ABC123 ") == "ABC123")
    check("callsign spaces only",
        Adsb.clean_callsign("        ") == nil)
    check("callsign normal kept",
        Adsb.clean_callsign(" ANA123 ") == "ANA123")
    local ac = Adsb.normalize({
        hex = "86abcd", flight = "@@@@@@@@", r = "JA123A",
        lat = 34.5, lon = 135.5,
    })
    check("normalize placeholder to nil",
        ac ~= nil and ac.callsign == nil)
    check("label falls back to registration",
        Adsb.label_lines(ac, "ftkt")[1] == "JA123A")
    local ac2 = Adsb.normalize({
        hex = "86abcd", flight = "@@@@@@@@",
        lat = 34.5, lon = 135.5,
    })
    check("label falls back to hex",
        Adsb.label_lines(ac2, "ftkt")[1] == "86abcd")
    check("route query rejects placeholder",
        Route.usable_callsign("@@@@@@@@") == nil
        and Route.build_url("@@@@@@@@") == nil)
    -- 便詳細の位置は既定で小数第3位、フル桁は第6位。
    check("position text 3 decimals",
        Adsb.position_text(34.12521, 134.55156)
            == "34.125, 134.552",
        Adsb.position_text(34.12521, 134.55156))
    check("position text full",
        Adsb.position_text(34.12521, 134.55156, true)
            == "34.125210, 134.551560")
    check("position text unknown",
        Adsb.position_text(nil, 134.5) == "不明"
        and Adsb.position_text(34.5, nil, true) == "不明")
end


--------------------------------------------------------------------------
-- AirLabs発着表と近傍推定分類
--------------------------------------------------------------------------

do
    check("airlabs iata normalize",
        AirLabs.normalize_iata(" kix ") == "KIX"
        and AirLabs.normalize_iata("KI") == nil
        and AirLabs.normalize_iata("KIXX") == nil
        and AirLabs.normalize_iata("K1X") == nil
        and AirLabs.normalize_iata(nil) == nil)
    check("airlabs key parse plain",
        AirLabs.parse_key("abc123\n") == "abc123"
        and AirLabs.parse_key("  abc123  \r\n") == "abc123")
    check("airlabs key parse comments and bom",
        AirLabs.parse_key("# コメント\n\nabc123\n") == "abc123"
        and AirLabs.parse_key("\239\187\191abc123") == "abc123"
        and AirLabs.parse_key("\"abc123\"") == "abc123")
    check("airlabs key parse template placeholder",
        AirLabs.parse_key("# 説明\nここにAPIキーを貼る\n") == nil
        and AirLabs.parse_key("") == nil
        and AirLabs.parse_key(nil) == nil
        and AirLabs.parse_key("# コメントだけ\n") == nil)
    local dep_url = AirLabs.build_url("dep", "kix", "KEY123")
    check("airlabs dep url", dep_url ==
        "https://airlabs.co/api/v9/schedules?dep_iata=KIX"
        .. "&api_key=KEY123", dep_url)
    local arr_url = AirLabs.build_url("arr", "HND", "a b")
    check("airlabs arr url encoded", arr_url ~= nil
        and arr_url:find("arr_iata=HND", 1, true) ~= nil
        and arr_url:find("api_key=a%20b", 1, true) ~= nil,
        arr_url)
    check("airlabs url needs key",
        AirLabs.build_url("dep", "KIX", "") == nil
        and AirLabs.build_url("dep", "XX", "KEY") == nil)

    -- 出発便：遅延・コードシェア・欠航・項目欠落を含む。
    local dep_flights, dep_err = AirLabs.parse({
        response = {
            {
                airline_iata = "NH", flight_iata = "NH123",
                flight_icao = "ANA123",
                dep_iata = "KIX", dep_terminal = "1",
                dep_gate = "12",
                dep_time = "2026-12-19 19:00",
                dep_estimated = "2026-12-19 19:25",
                dep_delayed = 25,
                arr_iata = "HND", arr_terminal = "2",
                arr_gate = "55", arr_baggage = "3",
                arr_time = "2026-12-19 20:10",
                status = "scheduled",
            },
            {
                airline_iata = "JL", flight_iata = "JL456",
                cs_airline_iata = "AA",
                cs_flight_iata = "AA7890",
                dep_iata = "KIX",
                dep_time = "2026-12-19 18:00",
                arr_iata = "NRT",
                arr_time = "2026-12-19 19:20",
                status = "cancelled",
            },
            {
                flight_iata = "MM789",
                dep_iata = "KIX",
                dep_time = "2026-12-19 17:30",
                dep_actual = "2026-12-19 17:32",
                arr_iata = "CTS",
                status = "active",
            },
            { status = "scheduled" }, -- 便名も相手空港も無い行
        },
    }, "dep")
    check("airlabs dep parse", dep_flights ~= nil
        and #dep_flights == 3, dep_err)
    check("airlabs dep sorted by effective",
        dep_flights[1].flight_iata == "MM789"
        and dep_flights[2].flight_iata == "JL456"
        and dep_flights[3].flight_iata == "NH123")
    check("airlabs dep delayed",
        dep_flights[3].delay_min == 25
        and dep_flights[3].status_ja == "予定")
    local dep_time, dep_kind =
        AirLabs.display_time(dep_flights[3], "dep")
    check("airlabs dep estimated time",
        dep_time == "19:25" and dep_kind == "estimated",
        dep_time)
    local act_time, act_kind =
        AirLabs.display_time(dep_flights[1], "dep")
    check("airlabs dep actual time",
        act_time == "17:32" and act_kind == "actual")
    check("airlabs codeshare and cancelled",
        dep_flights[2].codeshare == true
        and dep_flights[2].status_ja == "欠航")
    check("airlabs other airport dep",
        dep_flights[3].other_iata == "HND")

    -- 到着便：到着済・遅延はarr側を優先する。
    local arr_flights = AirLabs.parse({
        response = {
            {
                flight_iata = "NH999",
                dep_iata = "HND",
                dep_time = "2026-12-19 16:00",
                arr_iata = "KIX", arr_terminal = 1,
                arr_gate = "9", arr_baggage = "2",
                arr_time = "2026-12-19 17:10",
                arr_actual = "2026-12-19 17:40",
                arr_delayed = 30, dep_delayed = 5,
                status = "landed",
            },
        },
    }, "arr")
    check("airlabs arr parse", arr_flights ~= nil
        and #arr_flights == 1
        and arr_flights[1].other_iata == "HND"
        and arr_flights[1].delay_min == 30
        and arr_flights[1].status_ja == "到着済"
        and arr_flights[1].arr_terminal == "1")
    local arr_time, arr_kind =
        AirLabs.display_time(arr_flights[1], "arr")
    check("airlabs arr actual time",
        arr_time == "17:40" and arr_kind == "actual")

    -- エラー応答・空・形式不正。
    local err_flights, err_msg = AirLabs.parse({
        error = { code = "invalid_api_key",
            message = "Invalid API key" },
    }, "dep")
    check("airlabs error json", err_flights == nil
        and err_msg == "Invalid API key", err_msg)
    local empty = AirLabs.parse({ response = {} }, "arr")
    check("airlabs empty", empty ~= nil and #empty == 0)
    check("airlabs garbage",
        AirLabs.parse(nil, "dep") == nil
        and AirLabs.parse({}, "dep") == nil
        and AirLabs.parse("x", "dep") == nil)
    check("airlabs time hhmm",
        AirLabs.time_hhmm("2026-12-19 09:05") == "09:05"
        and AirLabs.time_hhmm(nil) == nil
        and AirLabs.time_hhmm("不明") == nil)

    -- 表表示の整形：時刻併記、遅延バッジ、ゲート表記。
    check("airlabs time pair delayed",
        AirLabs.time_pair_text(dep_flights[3], "dep")
            == "19:00->19:25")
    check("airlabs time pair actual",
        AirLabs.time_pair_text(arr_flights[1], "arr")
            == "17:10->17:40")
    check("airlabs time pair on time",
        AirLabs.time_pair_text(dep_flights[2], "dep")
            == "18:00")
    check("airlabs delay badge threshold",
        AirLabs.delay_badge(arr_flights[1]) == true
        and AirLabs.delay_badge(dep_flights[3]) == false
        and AirLabs.delay_badge({ delay_min = 29 }) == false
        and AirLabs.delay_badge({ delay_min = 93 }) == true
        and AirLabs.delay_badge({}) == false)
    check("airlabs terminal gate text",
        AirLabs.terminal_gate_text(dep_flights[3], "dep")
            == "T1 / G12"
        and AirLabs.terminal_gate_text(arr_flights[1], "arr")
            == "T1 / G9 / B2"
        and AirLabs.terminal_gate_text(
            { dep_gate = "G6" }, "dep") == "G6"
        and AirLabs.terminal_gate_text({}, "dep") == "")

    -- コードシェア集約：運航便JQ16へ他3便をまとめる。
    local cs_flights = AirLabs.parse({
        response = {
            { flight_iata = "QF1234",
                cs_flight_iata = "JQ16",
                dep_iata = "KIX", dep_terminal = "1",
                dep_time = "2026-12-19 21:38",
                dep_estimated = "2026-12-19 23:11",
                dep_delayed = 93,
                arr_iata = "CNS", status = "scheduled" },
            { flight_iata = "JQ16",
                dep_iata = "KIX", dep_terminal = "1",
                dep_time = "2026-12-19 21:38",
                dep_estimated = "2026-12-19 23:11",
                dep_delayed = 93,
                arr_iata = "CNS", status = "scheduled" },
            { flight_iata = "AA5678",
                cs_flight_iata = "JQ16",
                dep_iata = "KIX", dep_terminal = "1",
                dep_time = "2026-12-19 21:38",
                arr_iata = "CNS", status = "scheduled" },
            { flight_iata = "BA9012",
                cs_flight_iata = "JQ16",
                dep_iata = "KIX", dep_terminal = "1",
                dep_time = "2026-12-19 21:38",
                arr_iata = "CNS", status = "scheduled" },
            -- 同時刻でも行先が違えば集約しない。
            { flight_iata = "NH100",
                dep_iata = "KIX", dep_terminal = "1",
                dep_time = "2026-12-19 21:38",
                arr_iata = "HND", status = "scheduled" },
            -- 定刻順の確認用に早い便を末尾へ置く。
            { flight_iata = "MM200",
                dep_iata = "KIX",
                dep_time = "2026-12-19 20:00",
                arr_iata = "NRT", status = "scheduled" },
        },
    }, "dep")
    -- 実効時刻順：推定の無いコードシェア行（21:38）が、
    -- 推定23:11の運航便・QF行より前に来る。
    check("airlabs effective sort stable",
        cs_flights[1].flight_iata == "MM200"
        and cs_flights[2].flight_iata == "AA5678")
    local aggregated = AirLabs.aggregate_codeshares(
        cs_flights, "dep")
    -- 集約後は代表便の実効時刻順（MM200 20:00、NH100 21:38、
    -- JQ16は推定23:11で末尾）。
    check("airlabs codeshare aggregated",
        #aggregated == 3
        and aggregated[3].flight_iata == "JQ16"
        and aggregated[3].codeshare_count == 3,
        #aggregated)
    check("airlabs codeshare label",
        AirLabs.flight_label(aggregated[3])
            == "JQ16 (+他3便)")
    check("airlabs codeshare list kept",
        aggregated[3].codeshare_flights[1] == "AA5678"
        and aggregated[3].codeshare_flights[2] == "BA9012"
        and aggregated[3].codeshare_flights[3] == "QF1234")
    check("airlabs codeshare off label ascii",
        AirLabs.flight_label(cs_flights[3]) == "AA5678 (CS)"
        or AirLabs.flight_label(cs_flights[2]) == "AA5678 (CS)")
    check("airlabs aggregate does not mutate",
        cs_flights[1].codeshare_count == nil)
    check("airlabs aggregated time pair",
        AirLabs.time_pair_text(aggregated[3], "dep")
            == "21:38->23:11"
        and AirLabs.delay_badge(aggregated[3]))

    -- 実効時刻：実績→推定→定刻、日付を含むUnix秒で扱う。
    local JST = 9 * 3600
    check("airlabs epoch utc basics",
        AirLabs.epoch_utc("1970-01-01 00:00") == 0
        and AirLabs.epoch_utc("2026-12-20 00:05")
            - AirLabs.epoch_utc("2026-12-19 23:55") == 600
        and AirLabs.epoch_utc("2024-02-29 12:00") ~= nil
        and AirLabs.epoch_utc("2026-02-29 12:00") == nil
        and AirLabs.epoch_utc("2026-13-01 12:00") == nil
        and AirLabs.epoch_utc("不明") == nil
        and AirLabs.epoch_utc(nil) == nil)
    local eff, eff_kind = AirLabs.effective_time({
        arr_time = "2026-12-19 17:10",
        arr_estimated = "2026-12-19 17:30",
        arr_actual = "2026-12-19 17:40",
    }, "arr", JST)
    check("airlabs effective actual first",
        eff_kind == "actual"
        and eff == AirLabs.epoch_utc("2026-12-19 08:40"))
    eff, eff_kind = AirLabs.effective_time({
        arr_time = "2026-12-19 17:10",
        arr_estimated = "2026-12-19 17:30",
    }, "arr", JST)
    check("airlabs effective estimated second",
        eff_kind == "estimated"
        and eff == AirLabs.epoch_utc("2026-12-19 08:30"))
    eff, eff_kind = AirLabs.effective_time({
        dep_time = "2026-12-19 17:10",
    }, "dep", JST)
    check("airlabs effective scheduled last",
        eff_kind == "scheduled"
        and eff == AirLabs.epoch_utc("2026-12-19 08:10"))
    -- *_utc項目があれば現地時刻項目より優先する。
    eff, eff_kind = AirLabs.effective_time({
        arr_actual = "2026-12-20 01:00",
        arr_actual_utc = "2026-12-19 15:00",
        arr_estimated_utc = "2026-12-19 14:00",
    }, "arr", JST)
    check("airlabs effective prefers utc fields",
        eff_kind == "actual"
        and eff == AirLabs.epoch_utc("2026-12-19 15:00"))
    check("airlabs effective unknown time",
        AirLabs.effective_time({}, "dep", JST) == nil
        and AirLabs.effective_time(
            { dep_time = "不明" }, "dep", JST) == nil)
    -- 異常時刻ガード：定刻から±6時間以上乖離した推定・実績は
    -- 無視して定刻へフォールバックする（閾値は定数で明示）。
    check("airlabs deviation threshold constant",
        AirLabs.MAX_TIME_DEVIATION_S == 6 * 3600)
    local function guarded_eff(estimated)
        local e, k = AirLabs.effective_time({
            dep_time = "2026-12-19 12:00",
            dep_estimated = estimated,
        }, "dep", JST)
        return e, k
    end
    local sched_epoch =
        AirLabs.epoch_utc("2026-12-19 03:00") -- JST 12:00
    eff, eff_kind = guarded_eff("2026-12-19 17:59")
    check("airlabs guard keeps just under +6h",
        eff_kind == "estimated"
        and eff == sched_epoch + 5 * 3600 + 59 * 60)
    eff, eff_kind = guarded_eff("2026-12-19 18:00")
    check("airlabs guard drops exactly +6h",
        eff_kind == "scheduled" and eff == sched_epoch)
    eff, eff_kind = guarded_eff("2026-12-19 06:01")
    check("airlabs guard keeps just over -6h",
        eff_kind == "estimated"
        and eff == sched_epoch - (5 * 3600 + 59 * 60))
    eff, eff_kind = guarded_eff("2026-12-19 06:00")
    check("airlabs guard drops exactly -6h",
        eff_kind == "scheduled" and eff == sched_epoch)
    -- 日付ズレ（翌日同時刻など）はガードに掛かる。
    eff, eff_kind = guarded_eff("2026-12-20 12:30")
    check("airlabs guard drops date shift",
        eff_kind == "scheduled" and eff == sched_epoch)
    -- 実績が異常でも推定が正常なら推定を採る。
    eff, eff_kind = AirLabs.effective_time({
        dep_time = "2026-12-19 12:00",
        dep_estimated = "2026-12-19 13:33",
        dep_actual = "2026-12-20 13:00",
    }, "dep", JST)
    check("airlabs guard falls back to estimated",
        eff_kind == "estimated"
        and eff == sched_epoch + 93 * 60)
    -- 時刻併記・表示時刻にもガードを適用し、正常な遅延は残す。
    check("airlabs guard time pair and display",
        AirLabs.time_pair_text({
            dep_time = "2026-12-19 21:38",
            dep_estimated = "2026-12-20 23:11",
        }, "dep") == "21:38"
        and AirLabs.time_pair_text({
            dep_time = "2026-12-19 21:38",
            dep_estimated = "2026-12-19 23:11",
        }, "dep") == "21:38->23:11")
    local disp, disp_kind = AirLabs.display_time({
        arr_time = "2026-12-19 17:10",
        arr_estimated = "2026-12-18 17:40",
    }, "arr")
    check("airlabs guard display time scheduled",
        disp == "17:10" and disp_kind == "scheduled")
    -- parse時：ガードに掛かった推定では遅延バッジを出さず、
    -- 遅延表示は定刻扱い（0分）になる。正常な遅延は維持する。
    local guarded_flights = AirLabs.parse({
        response = {
            { flight_iata = "XX100", dep_iata = "KIX",
                dep_time = "2026-12-19 12:00",
                dep_estimated = "2026-12-20 13:00",
                dep_delayed = 1500,
                arr_iata = "HND", status = "scheduled" },
            { flight_iata = "XX200", dep_iata = "KIX",
                dep_time = "2026-12-19 12:00",
                dep_estimated = "2026-12-19 13:33",
                dep_delayed = 93,
                arr_iata = "HND", status = "scheduled" },
        },
    }, "dep")
    local by_iata = {}
    for _, f in ipairs(guarded_flights) do
        by_iata[f.flight_iata] = f
    end
    check("airlabs guard suppresses delay badge",
        by_iata.XX100.delay_min == 0
        and AirLabs.delay_badge(by_iata.XX100) == false
        and by_iata.XX100.changed_time == nil
        and by_iata.XX100.effective_kind == "scheduled")
    check("airlabs guard keeps normal delay",
        by_iata.XX200.delay_min == 93
        and AirLabs.delay_badge(by_iata.XX200) == true
        and by_iata.XX200.changed_time
            == "2026-12-19 13:33")
    -- クレンジング後の並び替え：異常推定（翌日）の便も定刻が
    -- 直近帯にあれば1ページ目先頭側へ来る。
    local guard_now = AirLabs.epoch_utc("2026-12-19 03:05")
    local guard_ordered = AirLabs.order_flights({
        { flight_iata = "FUTURE",
            dep_time = "2026-12-19 15:00" },
        { flight_iata = "NEAR",
            dep_time = "2026-12-19 12:00",
            dep_estimated = "2026-12-20 13:00" },
        { flight_iata = "PAST",
            dep_time = "2026-12-19 10:00" },
    }, "dep", guard_now, false, JST)
    check("airlabs guard order near band first",
        guard_ordered[1].flight_iata == "NEAR"
        and guard_ordered[2].flight_iata == "FUTURE"
        and guard_ordered[3].flight_iata == "PAST")
    -- parseが*_utc項目を取り込み、実効時刻を付ける。
    local utc_flights = AirLabs.parse({
        response = { {
            flight_iata = "NH1", dep_iata = "KIX",
            dep_time = "2026-12-19 23:55",
            dep_time_utc = "2026-12-19 14:55",
            arr_iata = "HND", status = "scheduled",
        } },
    }, "dep")
    check("airlabs parse keeps utc fields",
        utc_flights[1].dep_time_utc == "2026-12-19 14:55"
        and utc_flights[1].effective_time
            == AirLabs.epoch_utc("2026-12-19 14:55")
        and utc_flights[1].effective_kind == "scheduled")

    -- 日跨ぎ：23:55（前日）→00:05→00:30（翌日）の順序を保つ。
    local midnight_now =
        AirLabs.epoch_utc("2026-12-19 15:00") -- JST 12/20 00:00
    local midnight = AirLabs.order_flights({
        { flight_iata = "C3",
            dep_time = "2026-12-20 00:30" },
        { flight_iata = "A1",
            dep_time = "2026-12-19 23:55" },
        { flight_iata = "B2",
            dep_time = "2026-12-20 00:05" },
    }, "dep", midnight_now, false, JST)
    check("airlabs order across midnight",
        midnight[1].flight_iata == "A1"
        and midnight[2].flight_iata == "B2"
        and midnight[3].flight_iata == "C3")

    -- cutoff＝現在−10分：直前10分以内と未来が先頭グループ、
    -- 10分より前は末尾グループ、時刻不明は最後。
    local noon = AirLabs.epoch_utc("2026-12-19 12:00")
    local function utc_flight(iata, hhmm)
        return { flight_iata = iata,
            dep_time_utc = hhmm
                and ("2026-12-19 " .. hhmm) or nil }
    end
    local cutoff_input = {
        utc_flight("PAST30", "11:30"),
        utc_flight("FUTURE", "12:30"),
        utc_flight("NOTIME", nil),
        utc_flight("PAST5", "11:55"),
        utc_flight("PAST60", "11:00"),
        utc_flight("EDGE", "11:50"),
    }
    local ordered = AirLabs.order_flights(
        cutoff_input, "dep", noon, false, JST)
    check("airlabs order cutoff grouping",
        ordered[1].flight_iata == "EDGE"
        and ordered[2].flight_iata == "PAST5"
        and ordered[3].flight_iata == "FUTURE"
        and ordered[4].flight_iata == "PAST60"
        and ordered[5].flight_iata == "PAST30"
        and ordered[6].flight_iata == "NOTIME")
    check("airlabs order does not mutate input",
        cutoff_input[1].flight_iata == "PAST30")
    local hidden = AirLabs.order_flights(
        cutoff_input, "dep", noon, true, JST)
    check("airlabs order hide past",
        #hidden == 4
        and hidden[1].flight_iata == "EDGE"
        and hidden[2].flight_iata == "PAST5"
        and hidden[3].flight_iata == "FUTURE"
        and hidden[4].flight_iata == "NOTIME")
    -- 同時刻は便名順で安定させる。
    local tied = AirLabs.order_flights({
        utc_flight("ZZ9", "12:30"),
        utc_flight("AA1", "12:30"),
    }, "dep", noon, false, JST)
    check("airlabs order tie by flight number",
        tied[1].flight_iata == "AA1"
        and tied[2].flight_iata == "ZZ9")

    -- 集約後の代表実効時刻でcutoff判定する。運航便JQ16は
    -- 定刻11:00（過去）でも推定12:30（未来）なので、
    -- 非表示設定でも残り、未来便の位置に並ぶ。
    local rep_flights = AirLabs.parse({
        response = {
            { flight_iata = "QF1234",
                cs_flight_iata = "JQ16",
                dep_iata = "KIX", dep_terminal = "1",
                dep_time_utc = "2026-12-19 11:00",
                dep_time = "2026-12-19 20:00",
                arr_iata = "CNS", status = "scheduled" },
            { flight_iata = "JQ16",
                dep_iata = "KIX", dep_terminal = "1",
                dep_time_utc = "2026-12-19 11:00",
                dep_time = "2026-12-19 20:00",
                dep_estimated_utc = "2026-12-19 12:30",
                dep_estimated = "2026-12-19 21:30",
                arr_iata = "CNS", status = "scheduled" },
            { flight_iata = "NH100",
                dep_iata = "KIX",
                dep_time_utc = "2026-12-19 12:10",
                dep_time = "2026-12-19 21:10",
                arr_iata = "HND", status = "scheduled" },
            { flight_iata = "MM200",
                dep_iata = "KIX",
                dep_time_utc = "2026-12-19 11:30",
                dep_time = "2026-12-19 20:30",
                arr_iata = "NRT", status = "scheduled" },
        },
    }, "dep")
    local rep_ordered = AirLabs.order_flights(
        AirLabs.aggregate_codeshares(rep_flights, "dep"),
        "dep", noon, true, JST)
    check("airlabs aggregated representative effective",
        #rep_ordered == 2
        and rep_ordered[1].flight_iata == "NH100"
        and rep_ordered[2].flight_iata == "JQ16"
        and rep_ordered[2].codeshare_count == 1,
        #rep_ordered)

    -- 相手空港の短い都市名。
    check("airlabs counterpart short names",
        AirLabs.counterpart_text("NRT",
            "Narita International Airport") == "NRT 成田"
        and AirLabs.counterpart_text("CNS") == "CNS ケアンズ"
        and AirLabs.counterpart_text("PVG") == "PVG 上海浦東"
        and AirLabs.counterpart_text("MNL") == "MNL マニラ"
        and AirLabs.counterpart_text("HND",
            "東京国際空港・羽田") == "HND 羽田")
    check("airlabs counterpart derived domestic",
        AirLabs.counterpart_text("XYZ",
            "Somewhere Airport") == "XYZ Somewhere"
        and AirLabs.counterpart_text("XYZ",
            "どこか空港") == "XYZ どこか")
    check("airlabs counterpart unknown iata only",
        AirLabs.counterpart_text("XYZ") == "XYZ"
        and AirLabs.counterpart_text("XYZ",
            "A Very Long Airport Name Indeed Airport")
            == "XYZ")

    -- 近傍推定分類。bearingは空港から機体への方位。
    local function nearby(over)
        local ac = {
            hex = "abc123", dist_km = 20, bearing_deg = 90,
            track_deg = 270, alt_ft = 5000,
            baro_rate_fpm = -800, ground = false,
        }
        for k, v in pairs(over or {}) do ac[k] = v end
        return ac
    end
    -- 空港の東20km、降下しながら西へ接近＝到着推定。
    check("nearby descending approach is arrival",
        AirLabs.classify_nearby(nearby()) == "arr")
    -- 空港の東20km、上昇しながら東へ離脱＝出発推定。
    check("nearby climbing departure",
        AirLabs.classify_nearby(nearby({
            track_deg = 90, baro_rate_fpm = 1200,
        })) == "dep")
    -- 低高度で水平に接近＝最終進入として到着推定。
    check("nearby low approach is arrival",
        AirLabs.classify_nearby(nearby({
            alt_ft = 2000, baro_rate_fpm = 0,
        })) == "arr")
    -- 高高度を水平通過＝対象外。
    check("nearby level transit excluded",
        AirLabs.classify_nearby(nearby({
            alt_ft = 30000, baro_rate_fpm = 0,
        })) == nil)
    -- 降下していても離れていく機体は到着ではない。
    check("nearby descending away excluded",
        AirLabs.classify_nearby(nearby({
            track_deg = 90, baro_rate_fpm = -800,
        })) == nil)
    -- 地上機は近傍のみ、遠方の地上機は対象外。
    check("nearby ground",
        AirLabs.classify_nearby(nearby({
            ground = true, dist_km = 2, alt_ft = nil,
        })) == "ground"
        and AirLabs.classify_nearby(nearby({
            ground = true, dist_km = 25, alt_ft = nil,
        })) == nil)
    check("nearby out of range",
        AirLabs.classify_nearby(nearby({ dist_km = 40 })) == nil)
    local grouped = AirLabs.classify_nearby_list({
        nearby({ hex = "a1", dist_km = 25 }),
        nearby({ hex = "a2", dist_km = 10 }),
        nearby({ hex = "d1", track_deg = 90,
            baro_rate_fpm = 1000 }),
        nearby({ hex = "g1", ground = true, dist_km = 1,
            alt_ft = nil }),
        nearby({ hex = "x1", alt_ft = 30000,
            baro_rate_fpm = 0 }),
    })
    check("nearby list grouped and sorted",
        #grouped.arr == 2 and grouped.arr[1].hex == "a2"
        and #grouped.dep == 1 and #grouped.ground == 1)
end


--------------------------------------------------------------------------
-- 端末判定・軽量モード・フォント補正（v1.2.6）
--------------------------------------------------------------------------

do
    -- 低解像度判定：800x600（横置き・縦置きとも）は軽量対象、
    -- PW3 1448x1072は対象外。長辺1000pxちょうどは対象外。
    check("low res basic landscape",
        DeviceLogic.is_low_res(800, 600, nil))
    check("low res basic portrait",
        DeviceLogic.is_low_res(600, 800, nil))
    check("low res pw3 not low",
        not DeviceLogic.is_low_res(1448, 1072, nil))
    check("low res boundary 1000",
        not DeviceLogic.is_low_res(1000, 750, nil)
        and DeviceLogic.is_low_res(999, 750, nil))
    -- モデル名にBasicを含む場合は寸法によらず対象
    -- （大文字小文字を問わない）。
    check("low res model basic",
        DeviceLogic.is_low_res(1448, 1072, "Kindle Basic")
        and DeviceLogic.is_low_res(1448, 1072, "kindle BASIC 7")
        and not DeviceLogic.is_low_res(1448, 1072,
            "Kindle Paperwhite"))
    -- 不明値は通常モード（PW3を壊さない）。
    check("low res unknown is full",
        not DeviceLogic.is_low_res(nil, nil, nil)
        and not DeviceLogic.is_low_res(0, 0, nil)
        and not DeviceLogic.is_low_res(nil, nil, 42))

    -- 設定の解決：手動が自動判定に優先し、不明値は自動。
    check("light auto on basic",
        DeviceLogic.light_mode("auto", 800, 600, nil))
    check("light auto off pw3",
        not DeviceLogic.light_mode("auto", 1448, 1072, nil))
    check("light manual on pw3",
        DeviceLogic.light_mode("on", 1448, 1072, nil))
    check("light manual off basic",
        not DeviceLogic.light_mode("off", 800, 600, nil))
    check("light unknown setting is auto",
        DeviceLogic.light_mode("bogus", 800, 600, nil)
        and not DeviceLogic.light_mode(nil, 1448, 1072, nil))
    check("light setting labels",
        DeviceLogic.setting_label("auto", true)
            == "自動（現在ON）"
        and DeviceLogic.setting_label("auto", false)
            == "自動（現在OFF）"
        and DeviceLogic.setting_label("on", true) == "ON"
        and DeviceLogic.setting_label("off", false) == "OFF")
    check("light state labels",
        DeviceLogic.state_label("auto", true) == "自動ON"
        and DeviceLogic.state_label("auto", false) == "自動OFF"
        and DeviceLogic.state_label("on", true) == "手動ON"
        and DeviceLogic.state_label("off", false) == "手動OFF")

    -- DPI推定。
    check("estimate dpi basic",
        DeviceLogic.estimate_dpi(800, 600) == 167
        and DeviceLogic.estimate_dpi(600, 800) == 167)
    check("estimate dpi pw3",
        DeviceLogic.estimate_dpi(1448, 1072) == 300)
    check("estimate dpi unknown is reference",
        DeviceLogic.estimate_dpi(nil, nil) == 300
        and DeviceLogic.estimate_dpi(0, 0) == 300)

    -- フォント補正：PW3は1倍（従来と同一）、167ppiは300/167倍、
    -- 上限1.8・下限1、不明DPIは1倍。
    check("font factor pw3 is 1",
        DeviceLogic.font_factor(300) == 1
        and DeviceLogic.font_factor(400) == 1)
    check("font factor basic",
        approx(DeviceLogic.font_factor(167), 300 / 167, 0.001))
    check("font factor capped",
        DeviceLogic.font_factor(100) == 1.8)
    check("font factor unknown is 1",
        DeviceLogic.font_factor(nil) == 1
        and DeviceLogic.font_factor(0) == 1
        and DeviceLogic.font_factor("x") == 1)
    -- 物理サイズの同等性：名目19の文字は、PW3では19pt、
    -- 800x600・167ppiではレイアウト倍率×補正で約19ptに戻り、
    -- DPI換算後の物理サイズ（pt×DPI/300）がほぼ一致する。
    local pw3_pt = DeviceLogic.font_point_size(19, 1448, 1072, 300)
    local basic_pt = DeviceLogic.font_point_size(19, 800, 600, 167)
    check("font point pw3 nominal", approx(pw3_pt, 19, 0.001),
        pw3_pt)
    check("font point basic near nominal",
        approx(basic_pt, 19, 0.4), basic_pt)
    check("font physical parity",
        approx(basic_pt * 167 / 300,
            pw3_pt * DeviceLogic.layout_scale(800, 600), 0.25),
        basic_pt * 167 / 300)
    check("layout scale pw3 is 1",
        DeviceLogic.layout_scale(1448, 1072) == 1
        and DeviceLogic.layout_scale(nil, nil) == 1)

    -- 取得間隔の下限（軽量時のみ）。
    check("polling floor mains",
        DeviceLogic.polling_interval(10, "mains", true) == 30
        and DeviceLogic.polling_interval(20, "mains", true) == 30
        and DeviceLogic.polling_interval(60, "mains", true) == 60)
    check("polling floor battery",
        DeviceLogic.polling_interval(20, "battery", true) == 60
        and DeviceLogic.polling_interval(60, "battery", true) == 60)
    check("polling full unchanged",
        DeviceLogic.polling_interval(10, "mains", false) == 10
        and DeviceLogic.polling_interval(15, "battery", false)
            == 15)

    -- ラベル上限・空港ラベル上限・履歴・全面更新・照会ペース。
    check("label cap light",
        DeviceLogic.label_cap(20, true) == 10
        and DeviceLogic.label_cap(30, true) == 10
        and DeviceLogic.label_cap(10, true) == 10
        and DeviceLogic.label_cap(0, true) == 0
        and DeviceLogic.label_cap(20, false) == 20)
    check("airport label cap light",
        DeviceLogic.airport_label_cap("code", 40, true) == 20
        and DeviceLogic.airport_label_cap("name", 25, true) == 12
        and DeviceLogic.airport_label_cap("runway", 15, true) == 7
        and DeviceLogic.airport_label_cap("code", 40, false) == 40)
    check("history points light",
        DeviceLogic.history_max_points(true) == 120
        and DeviceLogic.history_max_points(false) == 240)
    check("full refresh period light",
        DeviceLogic.full_refresh_period(true) == 60
        and DeviceLogic.full_refresh_period(false) == 30)
    check("nearby route delay light",
        DeviceLogic.nearby_route_delay(true) == 0.3
        and DeviceLogic.nearby_route_delay(false) == 0)
    check("label candidate steps light",
        DeviceLogic.label_candidate_steps(true)
            < DeviceLogic.label_candidate_steps(false))

    -- 背景キャッシュキー：軽量分は通常分と区別され、
    -- 通常分のキーは従来形式のまま分解できる。
    local profile = { id = "builtin_misato",
        lat = 34.144528, lon = 135.406139 }
    local full_key = Background.key(profile, 50, "WADLR", 760)
    local light_key = Background.key(profile, 50, "W-D--", 418, true)
    check("background key light suffix",
        light_key:sub(-2) == "|L" and full_key:sub(-2) ~= "|L"
        and Background.file_name(light_key)
            ~= Background.file_name(full_key))
    local parsed_light = Background.parse_key(light_key)
    local parsed_full = Background.parse_key(full_key)
    check("background key parse light",
        parsed_light ~= nil and parsed_light.light == true
        and parsed_light.size_px == 418
        and parsed_light.layer_sig == "W-D--"
        and parsed_full ~= nil and parsed_full.light == false)

    -- 履歴上限の切替で既存分も切り捨てられる。
    local h = History.new({ max_points = 5 })
    for t = 1, 5 do
        h:append("aaa", { t = t * 10, alt_ft = 1000 })
    end
    h:set_max_points(2)
    check("history set max points trims",
        #h:points("aaa") == 2
        and h:points("aaa")[1].t == 40
        and h.max_points == 2)

    -- 空港ラベル上限の上書きでは点と滑走路線は減らない。
    local data = Airports.parse({
        airports = {
            { ident = "RJBB", name = "Kansai", type = "large_airport",
              lat = 34.427299, lon = 135.244003, iata = "KIX" },
            { ident = "RJOO", name = "Itami", type = "large_airport",
              lat = 34.780853, lon = 135.440829, iata = "ITM" },
            { ident = "RJZZ", name = "Small", type = "small_airport",
              lat = 34.15, lon = 135.41 },
        },
        runways = {
            { airport = "RJBB", le = "06R", he = "24L",
              le_lat = 34.42, le_lon = 135.23,
              he_lat = 34.44, he_lon = 135.26 },
        },
    })
    local function dist0() return 5 end
    local capped = Airports.visible(data, 10, dist0, 1)
    local allowed = 0
    for _, item in ipairs(capped) do
        if item.label_allowed then allowed = allowed + 1 end
    end
    check("airport label override keeps points and runways",
        #capped == 3 and allowed == 1
        and capped[1].runways ~= nil
        and #capped[1].runways == 1)
    local uncapped = Airports.visible(data, 10, dist0)
    local allowed_all = 0
    for _, item in ipairs(uncapped) do
        if item.label_allowed then allowed_all = allowed_all + 1 end
    end
    check("airport label default cap", allowed_all == 3)

    -- ラベル候補探索の削減とオフセット倍率。
    local items = {
        { ac = { hex = "a", callsign = "A", dist_km = 5,
                 alt_ft = 10000, gs_kt = 250 }, x = 400, y = 300 },
        { ac = { hex = "b", callsign = "B", dist_km = 6,
                 alt_ft = 10000, gs_kt = 250 }, x = 402, y = 300 },
    }
    local function measure(lines) return 80, 18 * #lines end
    local bounds = { x = 0, y = 0, w = 800, h = 600 }
    local chosen_l, rects_l = Adsb.place_labels(items, 10, nil,
        "ftkt", measure, bounds,
        { max_steps = 1, offset_scale = 0.55 })
    check("labels light steps still place",
        chosen_l[1] and chosen_l[2]
        and rects_l[1].x == 400 + 8,
        rects_l[1] and rects_l[1].x)
    -- 既定（PW3相当）では従来のオフセット14のまま。
    local chosen_f, rects_f = Adsb.place_labels(items, 20, nil,
        "ftkt", measure, bounds)
    check("labels full offset unchanged",
        chosen_f[1] and rects_f[1].x == 400 + 14)
end

print(string.format("passed %d, failed %d", passed, failed))
for _, name in ipairs(failures) do
    print("FAIL: " .. name)
end
if failed > 0 then
    os.exit(1)
end
