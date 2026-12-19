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

    -- ラベル優先順位：選択中＞近距離＞低高度。衝突は落とす。
    local items = {
        { ac = { hex = "a", callsign = "A", dist_km = 40,
                 alt_ft = 30000 }, x = 100, y = 100 },
        { ac = { hex = "b", callsign = "B", dist_km = 5,
                 alt_ft = 30000 }, x = 400, y = 100 },
        { ac = { hex = "c", callsign = "C", dist_km = 5,
                 alt_ft = 10000 }, x = 700, y = 100 },
        { ac = { hex = "d", callsign = "D", dist_km = 6,
                 alt_ft = 10000 }, x = 405, y = 100 },
    }
    local function measure(text) return #text * 10, 20 end
    local chosen = Adsb.select_labels(items, 2, nil, "ftkt", measure)
    check("labels max + priority", chosen[3] and chosen[2]
        and not chosen[1] and not chosen[4])
    chosen = Adsb.select_labels(items, 2, "a", "ftkt", measure)
    check("labels selected first", chosen[1] and chosen[3])
    chosen = Adsb.select_labels(items, 20, nil, "ftkt", measure)
    check("labels collision dropped", chosen[2] and not chosen[4],
        "d overlaps b")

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
    check("sparkline scaling",
        spark.segments[1][1].x == 0
        and spark.segments[2][2].x == 100
        and spark.segments[1][2].y == 0
        and spark.segments[2][1].y == 50)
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
    check("route airport text",
        Route.airport_text(route.origin)
            == "RJTT / HND Tokyo Haneda（Tokyo）",
        Route.airport_text(route.origin))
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

print(string.format("passed %d, failed %d", passed, failed))
for _, name in ipairs(failures) do
    print("FAIL: " .. name)
end
if failed > 0 then
    os.exit(1)
end
