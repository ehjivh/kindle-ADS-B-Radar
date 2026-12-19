--[[--
adsbradarの共有ベクタータイルキャッシュ（仕様書4.4）：デコード済み
MVTタイルから必要レイヤーを抽出し、簡略化し、チェックサム付きの
版番号付きテキストキャッシュ形式で、z/x/yごとに1ファイル保存する。

形式v1（テキストであり、手で確認・修復できる）：
  ADST1
  etag: <etag or ->
  fetched: <epoch>
  checksum: <ペイロードバイト列のAdler風合計>
  <ペイロード行>
ペイロード行：
  L <layer> <vt_code> <npaths>
  P <閉じているか0/1> <点数> x1 y1 ...   （パスごとに1行）
座標はタイルのextent単位（extent 4096）で、簡略化済みである。
レイヤー名は国土地理院のソースレイヤー名である。
--]]--

local TileCache = {}

-- 共有タイルキャッシュの容量上限。地図更新時に超えていたら、
-- 古いタイルから追い出す（Phase 3）。既定設定の全空域分は
-- 数MB程度であり、これは暴走防止の上限である。
TileCache.CAP_BYTES = 100 * 1024 * 1024

TileCache.WANTED_LAYERS = {
    WA = true, AdmBdry = true, RdCL = true,
    RailCL = true, RvrCL = true,
}

-- Phase 0の知見による保持規則（REPORT.md第1章）：
-- WA：海・海岸（51xx）と湖沼（5231／5233／5242）。河川ポリゴン
-- （5201等）は点数を支配するため落とす。
-- RdCL：国道、高速自動車国道等、都道府県道のみ。
function TileCache.keep_feature(layer_name, feature)
    if layer_name == "WA" then
        local c = feature.vt_code or 0
        return (c >= 5100 and c < 5200)
            or c == 5231 or c == 5233 or c == 5242
    elseif layer_name == "RdCL" then
        return feature.rdctg == "国道"
            or feature.rdctg == "高速自動車国道等"
            or feature.rdctg == "都道府県道"
    end
    return TileCache.WANTED_LAYERS[layer_name] == true
end

-- デコード済みMVTレイヤーから、保持対象の簡略化済みジオメトリを抽出する。
-- layers：adsbradar_mvt.decodeの出力。simplify_fn(pts, tol)。
-- {layer=, vt_code=, paths={{closed=, pts=},...}}の一覧を返す。
-- 1地物のパスはまとめて保持し、海の中の島のようなポリゴンの穴が
-- 偶奇規則で正しく塗り分けられるようにする。
function TileCache.extract(layers, tolerance, simplify_fn)
    local features = {}
    -- レイヤー順を固定し、キャッシュファイルを決定的に保つ。
    for _, layer_name in ipairs(
            { "WA", "AdmBdry", "RvrCL", "RailCL", "RdCL" }) do
        local layer = layers[layer_name]
        if layer then
            for _, f in ipairs(layer.features) do
                if f.paths and TileCache.keep_feature(layer_name, f) then
                    local paths = {}
                    for _, path in ipairs(f.paths) do
                        if #path.pts >= 4 then
                            local pts = simplify_fn(path.pts, tolerance)
                            if #pts >= 4 then
                                paths[#paths + 1] = {
                                    closed = path.closed and true
                                        or false,
                                    pts = pts,
                                }
                            end
                        end
                    end
                    if #paths > 0 then
                        features[#features + 1] = {
                            layer = layer_name,
                            vt_code = f.vt_code or 0,
                            paths = paths,
                        }
                    end
                end
            end
        end
    end
    return features
end

local function checksum(text)
    -- Adler-32風、算術のみ（ここではLua 5.1にビット演算がない）。
    local a, b = 1, 0
    for i = 1, #text do
        a = (a + text:byte(i)) % 65521
        b = (b + a) % 65521
    end
    return b * 65536 + a
end
TileCache.checksum = checksum

function TileCache.encode(features, etag, fetched_at)
    local lines = {}
    for _, f in ipairs(features) do
        lines[#lines + 1] = string.format("L %s %d %d",
            f.layer, f.vt_code, #f.paths)
        for _, path in ipairs(f.paths) do
            local parts = {
                "P", path.closed and "1" or "0",
                tostring(math.floor(#path.pts / 2)),
            }
            for i = 1, #path.pts do
                parts[#parts + 1] =
                    tostring(math.floor(path.pts[i] + 0.5))
            end
            lines[#lines + 1] = table.concat(parts, " ")
        end
    end
    local payload = table.concat(lines, "\n")
    if payload ~= "" then payload = payload .. "\n" end
    local header = table.concat({
        "ADST1",
        "etag: " .. (etag or "-"),
        "fetched: " .. tostring(fetched_at or 0),
        "checksum: " .. tostring(checksum(payload)),
        "",
    }, "\n")
    return header .. "\n" .. payload
end

-- キャッシュファイルをデコードする。地物とメタ情報{etag=, fetched=}、
-- またはnilとエラーメッセージを返す（破損キャッシュは呼び出し側が削除する）。
function TileCache.decode(text)
    if type(text) ~= "string" then
        return nil, "not a string"
    end
    local header, payload = text:match(
        "^(ADST1\n.-\n)\n(.*)$")
    if not header then
        -- 空のペイロード：ヘッダーは空行で終わる。
        header = text:match("^(ADST1\n.-\n)\n$")
        payload = ""
        if not header then
            return nil, "bad header"
        end
    end
    local etag = header:match("etag: ([^\n]*)")
    local fetched = tonumber(header:match("fetched: (%d+)"))
    local sum = tonumber(header:match("checksum: (%d+)"))
    if sum == nil or checksum(payload) ~= sum then
        return nil, "checksum mismatch"
    end
    local features = {}
    local current = nil
    for line in payload:gmatch("[^\n]+") do
        local layer, vt_code, npaths = line:match(
            "^L (%S+) (%-?%d+) (%d+)$")
        if layer then
            current = {
                layer = layer,
                vt_code = tonumber(vt_code),
                paths = {},
                _expected = tonumber(npaths),
            }
            features[#features + 1] = current
        else
            local closed, n, rest = line:match(
                "^P ([01]) (%d+) ?(.*)$")
            if not closed or not current then
                return nil, "bad payload line"
            end
            local pts = {}
            for num in rest:gmatch("%-?%d+") do
                pts[#pts + 1] = tonumber(num)
            end
            if #pts ~= tonumber(n) * 2 then
                return nil, "point count mismatch"
            end
            current.paths[#current.paths + 1] = {
                closed = closed == "1",
                pts = pts,
            }
        end
    end
    for _, f in ipairs(features) do
        if #f.paths ~= f._expected then
            return nil, "path count mismatch"
        end
        f._expected = nil
    end
    return features, {
        etag = (etag ~= "-" and etag or nil),
        fetched = fetched,
    }
end

function TileCache.tile_key(z, x, y)
    return z .. "/" .. x .. "/" .. y
end

-- タイルディレクトリ配下のキャッシュファイルパス。平坦な命名
-- （z_x_y.adst）により、ズームごとのサブディレクトリを作らない。
function TileCache.tile_path(tiles_dir, z, x, y)
    return string.format("%s/%d_%d_%d.adst", tiles_dir, z, x, y)
end

-- 未取得タイルの概算取得量（バイト）。ズームごとの平均は
-- Phase 0実測（z11約57KB、z10約51KB、z9約41KB、z8約29KB）。
-- 取得済みタイルはETag差分確認のみで、変更が無ければ
-- 本文を取得しないため、概算には含めない。
local EST_BYTES_FOR_ZOOM = {
    [8] = 29 * 1024, [9] = 41 * 1024,
    [10] = 51 * 1024, [11] = 57 * 1024,
}

function TileCache.estimate_bytes(tiles, is_cached_fn)
    local total, uncached = 0, 0
    for _, t in ipairs(tiles) do
        if not is_cached_fn(t) then
            uncached = uncached + 1
            total = total + (EST_BYTES_FOR_ZOOM[t.z] or 50 * 1024)
        end
    end
    return total, uncached
end

-- 容量上限を超えた分の追い出し計画。entriesは
-- {name=, bytes=, fetched=} の一覧、protectは削除しない
-- ファイル名の集合（今回の更新対象など）。古い順に、上限以下に
-- なるまで削除対象を選ぶ。削除対象名の一覧と解放バイト数を返す。
function TileCache.plan_eviction(entries, cap_bytes, protect)
    local total = 0
    for _, e in ipairs(entries) do
        total = total + (e.bytes or 0)
    end
    if total <= cap_bytes then
        return {}, 0
    end
    local sorted = {}
    for _, e in ipairs(entries) do
        if not (protect and protect[e.name]) then
            sorted[#sorted + 1] = e
        end
    end
    table.sort(sorted, function(a, b)
        return (a.fetched or 0) < (b.fetched or 0)
    end)
    local evict, freed = {}, 0
    for _, e in ipairs(sorted) do
        if total - freed <= cap_bytes then break end
        evict[#evict + 1] = e.name
        freed = freed + (e.bytes or 0)
    end
    return evict, freed
end

return TileCache
