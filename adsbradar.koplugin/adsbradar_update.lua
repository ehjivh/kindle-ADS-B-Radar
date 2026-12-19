--[[--
GitHub Releasesによる自己更新の純粋ロジック（Phase 3）。

astroframe.kopluginの自己更新方式を踏襲する：releases/latestを
確認し、新しい版があればzipアセットをダウンロードして展開し、
版を確認してからプラグインフォルダを入れ替える。ここは版比較と
リリースJSONの解析だけを担い、HTTP・展開・入れ替えはmain.lua側に
置く。リリースがまだ無いリポジトリでは、呼び出し側が404を
「リリースがまだない」として扱う。
--]]--

local Update = {}

Update.REPO = "ehjivh/kindle-ADS-B-Radar"
Update.LATEST_URL = "https://api.github.com/repos/"
    .. Update.REPO .. "/releases/latest"

-- 版文字列を数値の並びへ分解する。"v0.3.1"と"0.3.1"は同じ扱い。
local function version_parts(v)
    local out = {}
    for n in tostring(v or ""):gsub("^v", ""):gmatch("%d+") do
        out[#out + 1] = tonumber(n)
    end
    return out
end

-- aがbより新しければ1、古ければ-1、同じなら0を返す。
function Update.compare_versions(a, b)
    local pa, pb = version_parts(a), version_parts(b)
    for i = 1, math.max(#pa, #pb) do
        local x, y = pa[i] or 0, pb[i] or 0
        if x ~= y then
            return x > y and 1 or -1
        end
    end
    return 0
end

function Update.is_newer(tag, current)
    return Update.compare_versions(tag, current) > 0
end

-- 実行中コードの場所（debug.getinfoのsource）からプラグイン
-- フォルダを求める。フォルダ名や配置場所が標準と違っても
-- 自己更新が実際の配置先を対象にできるようにするためである
-- （2026-12-19実機：標準パスに無く退避に失敗した）。
-- sourceはファイル読み込み時に"@パス"の形になる。相対パスの
-- 場合はbase_dir（KOReaderのデータディレクトリ）からの相対
-- として解決し、base_dirが無ければ相対パスのまま返す。
-- sourceが使えない場合（nil、文字列チャンク、ファイル名のみ）
-- はfallback_dirを返す。
function Update.plugin_dir_from_source(source, fallback_dir,
        base_dir)
    if type(source) ~= "string" or source:sub(1, 1) ~= "@" then
        return fallback_dir
    end
    local path = source:sub(2)
    local dir = path:match("^(.*)/[^/]+$")
    if not dir or dir == "" then
        return fallback_dir
    end
    if dir:sub(1, 1) == "/" then
        return dir
    end
    dir = dir:gsub("^%./", "")
    if dir == "" or dir == "." then
        return fallback_dir
    end
    if type(base_dir) == "string" and base_dir ~= "" then
        return (base_dir:gsub("/+$", "")) .. "/" .. dir
    end
    return dir
end

local function trim(s)
    if type(s) ~= "string" then return nil end
    s = s:match("^%s*(.-)%s*$")
    if s == "" then return nil end
    return s
end

-- デコード済みreleases/latest応答を解析する。
-- {tag=, name=, notes=, asset_name=, asset_url=, asset_size=}
-- またはnilを返す。アセットは adsbradar-vX.Y.Z.zip を優先し、
-- 無ければ.zipで終わる最初のアセット、それも無ければ
-- ソースzipballへフォールバックする（展開側は両形式に対応する）。
function Update.parse_release(decoded)
    if type(decoded) ~= "table" then return nil end
    local tag = trim(decoded.tag_name)
    if not tag then return nil end
    local release = {
        tag = tag,
        name = trim(decoded.name),
        notes = type(decoded.body) == "string"
            and decoded.body or nil,
    }
    local fallback = nil
    if type(decoded.assets) == "table" then
        for _, asset in ipairs(decoded.assets) do
            if type(asset) == "table" then
                local name = trim(asset.name)
                local url = trim(asset.browser_download_url)
                if name and url then
                    if name:match("^adsbradar%-v.+%.zip$") then
                        release.asset_name = name
                        release.asset_url = url
                        release.asset_size =
                            type(asset.size) == "number"
                            and asset.size or nil
                        return release
                    elseif name:match("%.zip$") and not fallback then
                        fallback = {
                            name = name, url = url,
                            size = type(asset.size) == "number"
                                and asset.size or nil,
                        }
                    end
                end
            end
        end
    end
    if fallback then
        release.asset_name = fallback.name
        release.asset_url = fallback.url
        release.asset_size = fallback.size
    elseif trim(decoded.zipball_url) then
        release.asset_name = nil
        release.asset_url = trim(decoded.zipball_url)
        release.asset_size = nil
    end
    return release
end

-- リリースノートの要約。Markdownの見出し記号やリンク記法を
-- 落とし、先頭の数行だけを返す（確認ダイアログ表示用）。
function Update.summarize_notes(body, max_lines, max_chars)
    if type(body) ~= "string" then return nil end
    max_lines = max_lines or 6
    max_chars = max_chars or 400
    local lines = {}
    for raw_line in (body .. "\n"):gmatch("([^\n]*)\n") do
        local line = raw_line:gsub("\r$", "")
        line = line:gsub("^%s*#+%s*", "")
        line = line:gsub("%[(.-)%]%b()", "%1")
        line = line:gsub("^%s*[-*]%s+", "・")
        line = line:match("^%s*(.-)%s*$")
        if line ~= "" then
            lines[#lines + 1] = line
            if #lines >= max_lines then break end
        end
    end
    if #lines == 0 then return nil end
    local text = table.concat(lines, "\n")
    if #text > max_chars then
        text = text:sub(1, max_chars)
        -- UTF-8の継続バイトで切れた場合は境界まで戻す。
        while #text > 0 do
            local b = text:byte(#text)
            if b >= 0x80 and b < 0xC0 then
                text = text:sub(1, #text - 1)
            else
                break
            end
        end
        text = text .. "…"
    end
    return text
end

return Update
