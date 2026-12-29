--[[--
adsbradarの背景キャッシュ（仕様書4.4）。

設計上の選択：4ビットパックのビットマップではなく、永続化する
背景は水平スパンの一覧として保存する
（y、x、幅、4ビット階調）。理由は次のとおりである：
  * KOReaderのBlitbufferからピクセルを読み戻すことは、本プラグインが
    依存できるAPIではない（paintLineが実機に無いことは確認済みである）。
    一方、スパンは描画そのものの過程で記録できる。
  * 背景は大部分が平坦（海の塗り、細線）であるため、スパンは
    よく圧縮でき、paintRectの呼び出しだけで再描画できる。
  * 形式はテキストであり、確認できる。
セッション内では、main.luaが追加でオフスクリーンBlitbufferを保持し、
blitFromが使える場合はそれを貼る。スパンはフォールバックであり、
永続形式でもある。項目数には上限があり（MAX_ENTRIES、LRU）、
各ファイルにも容量上限がある。大きすぎる背景は単に
キャッシュしない。
--]]--

local Background = {}

Background.MAX_ENTRIES = 10
Background.MAX_FILE_BYTES = 2 * 1024 * 1024

-- 描画側が使う階調を4ビット値で表す（0=黒、
-- 15=白）。main.luaがこれらをBlitbufferの色へ対応付ける。
Background.GRAY = {
    water_fill = 12,
    coast = 4,
    lake = 8,
    admin = 9,
    river = 8,
    rail = 6,
    road = 10,
}

-- キャッシュキー：プロファイルの同一性＋中心＋レンジ＋有効なレイヤー
-- 署名＋ピクセル寸法。いずれかが変われば別のキーになるため、
-- 編集済みプロファイルに古い背景が表示されることはない。
-- 軽量モードでは末尾へ"|L"を付け、簡略化・レイヤー省略済みの
-- 背景を通常背景と取り違えない。通常時のキーは従来と同一で
-- あり、既存キャッシュはそのまま使える。
function Background.key(profile, range_km, layer_sig, size_px, light)
    local key = string.format("%s|%.6f,%.6f|%d|%s|%d",
        profile.id, profile.lat, profile.lon,
        range_km, layer_sig, size_px)
    if light then key = key .. "|L" end
    return key
end

-- キャッシュキーを分解する。{profile_id=, lat=, lon=,
-- range_km=, layer_sig=, size_px=, light=} またはnilを返す。
-- プロファイル別キャッシュ管理と、更新タイルに影響される
-- 背景だけの無効化に使う。末尾の"|L"は軽量モード生成分。
function Background.parse_key(key)
    if type(key) ~= "string" then return nil end
    local light = false
    if key:sub(-2) == "|L" then
        light = true
        key = key:sub(1, -3)
    end
    local id, lat, lon, range_km, sig, size = key:match(
        "^([^|]+)|(-?[%d%.]+),(-?[%d%.]+)|(%d+)|([^|]*)|(%d+)$")
    if not id then return nil end
    return {
        profile_id = id,
        lat = tonumber(lat), lon = tonumber(lon),
        range_km = tonumber(range_km),
        layer_sig = sig, size_px = tonumber(size),
        light = light,
    }
end

-- キーに対するファイルシステムで安全なファイル名（単純なハッシュ。衝突しても
-- キーはファイルヘッダーに保存され読み込み時に検証されるため、
-- 再生成の手間がかかるだけである）。
function Background.file_name(key)
    local h1, h2 = 5381, 0
    for i = 1, #key do
        h1 = (h1 * 33 + key:byte(i)) % 4294967296
        h2 = (h2 * 31 + key:byte(i)) % 4294967296
    end
    return string.format("bg_%08x%08x.adbg", h1, h2)
end

-- スパンを統合する：（y、階調、x）で並べ替え、同じ行・同じ階調で
-- 重なる／隣接するスパンを統合する。入力スパンは
-- {y=, x=, w=, g=}のテーブルであり、（y、x）順の新しい一覧を返す。
function Background.merge_spans(spans)
    local sorted = {}
    for _, s in ipairs(spans) do
        if s.w > 0 then
            sorted[#sorted + 1] = { y = s.y, x = s.x, w = s.w, g = s.g }
        end
    end
    table.sort(sorted, function(a, b)
        if a.y ~= b.y then return a.y < b.y end
        if a.g ~= b.g then return a.g < b.g end
        return a.x < b.x
    end)
    local merged = {}
    for _, s in ipairs(sorted) do
        local last = merged[#merged]
        if last and last.y == s.y and last.g == s.g
                and s.x <= last.x + last.w then
            local right = math.max(last.x + last.w, s.x + s.w)
            last.w = right - last.x
        else
            merged[#merged + 1] = s
        end
    end
    table.sort(merged, function(a, b)
        if a.y ~= b.y then return a.y < b.y end
        return a.x < b.x
    end)
    return merged
end

function Background.encode(key, size_px, spans, created_at)
    local lines = {
        "ADBG1",
        "key: " .. key,
        "size: " .. tostring(size_px),
        "created: " .. tostring(created_at or 0),
        "",
    }
    for _, s in ipairs(spans) do
        lines[#lines + 1] = string.format("%d %d %d %d",
            s.y, s.x, s.w, s.g)
    end
    return table.concat(lines, "\n") .. "\n"
end

-- スパンとメタ情報、またはnilとエラーを返す。
function Background.decode(text)
    if type(text) ~= "string" then
        return nil, "not a string"
    end
    if #text > Background.MAX_FILE_BYTES then
        return nil, "too large"
    end
    local header, payload = text:match("^(ADBG1\n.-\n)\n(.*)$")
    if not header then
        return nil, "bad header"
    end
    local meta = {
        key = header:match("key: ([^\n]*)"),
        size = tonumber(header:match("size: (%d+)")),
        created = tonumber(header:match("created: (%d+)")),
    }
    if not meta.key or not meta.size then
        return nil, "bad header fields"
    end
    local spans = {}
    for line in payload:gmatch("[^\n]+") do
        local y, x, w, g = line:match(
            "^(%-?%d+) (%-?%d+) (%d+) (%d+)$")
        if not y then
            return nil, "bad span line"
        end
        spans[#spans + 1] = {
            y = tonumber(y), x = tonumber(x),
            w = tonumber(w), g = tonumber(g),
        }
    end
    return spans, meta
end

--------------------------------------------------------------------------
-- LRU索引：{file=, key=, used=エポック秒}の一覧で、最新が末尾。
-- テキスト行「used<TAB>file<TAB>key」として保存する。
--------------------------------------------------------------------------

function Background.index_encode(entries)
    local lines = {}
    for _, e in ipairs(entries) do
        lines[#lines + 1] = string.format("%d\t%s\t%s",
            e.used or 0, e.file, e.key)
    end
    return table.concat(lines, "\n")
        .. (#lines > 0 and "\n" or "")
end

function Background.index_decode(text)
    local entries = {}
    if type(text) ~= "string" then return entries end
    for line in text:gmatch("[^\n]+") do
        local used, file, key = line:match("^(%d+)\t([^\t]+)\t(.*)$")
        if used then
            entries[#entries + 1] = {
                used = tonumber(used), file = file, key = key,
            }
        end
    end
    return entries
end

-- 項目に触れる（または追加する）。切り詰めた一覧と、呼び出し側が
-- ファイルを削除すべき追い出し項目の一覧を返す。
function Background.index_touch(entries, file, key, now, max_entries)
    local out = {}
    for _, e in ipairs(entries) do
        if e.file ~= file then
            out[#out + 1] = e
        end
    end
    out[#out + 1] = { used = now, file = file, key = key }
    local evicted = {}
    max_entries = max_entries or Background.MAX_ENTRIES
    while #out > max_entries do
        evicted[#evicted + 1] = table.remove(out, 1)
    end
    return out, evicted
end

return Background
