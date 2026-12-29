--[[--
機体ごとの受信履歴（仕様書6.2）：プラグイン稼働中に取得した
標本（時刻、高度、速度、位置）を機体ごとに蓄積し、便詳細画面の
高度スパークラインに使う。純Luaであり、ホスト側でテスト可能。

保持は有界とする：標本は最大保持時間と機体ごとの最大点数で
切り捨て、一定時間見えなくなった機体は除去し、追跡機体数にも
上限を置く。履歴はメモリ内のみで、ディスクへは保存しない。
--]]--

local History = {}
History.__index = History

History.DEFAULTS = {
    max_age_s = 1800, -- 標本の最大保持時間（30分）
    max_points = 240, -- 機体ごとの最大点数
    max_aircraft = 200, -- 追跡機体数の上限
    vanish_s = 600, -- この時間見えなければ機体ごと除去する
}

function History.new(opts)
    opts = opts or {}
    local self = setmetatable({}, History)
    for k, v in pairs(History.DEFAULTS) do
        self[k] = opts[k] or v
    end
    self.by_hex = {} -- hex -> {points={...}, last_t=}
    self.count_aircraft = 0
    return self
end

-- 標本を1件追加する。sample: {t=, alt_ft=, gs_kt=, lat=, lon=}
-- 時刻が前回以前の標本（重複取得など）は捨てる。
function History:append(hex, sample)
    if not hex or not sample or not sample.t then return false end
    local entry = self.by_hex[hex]
    if not entry then
        if self.count_aircraft >= self.max_aircraft then
            -- 上限到達時は、最も長く見えていない機体を落とす。
            local oldest_hex, oldest_t = nil, nil
            for h, e in pairs(self.by_hex) do
                if oldest_t == nil or e.last_t < oldest_t then
                    oldest_hex, oldest_t = h, e.last_t
                end
            end
            if oldest_hex then
                self.by_hex[oldest_hex] = nil
                self.count_aircraft = self.count_aircraft - 1
            end
        end
        entry = { points = {}, last_t = nil }
        self.by_hex[hex] = entry
        self.count_aircraft = self.count_aircraft + 1
    end
    if entry.last_t and sample.t <= entry.last_t then
        return false
    end
    entry.points[#entry.points + 1] = {
        t = sample.t, alt_ft = sample.alt_ft,
        gs_kt = sample.gs_kt, lat = sample.lat, lon = sample.lon,
    }
    entry.last_t = sample.t
    -- 最大点数と最大保持時間で先頭を切り捨てる。
    while #entry.points > self.max_points do
        table.remove(entry.points, 1)
    end
    local cutoff = sample.t - self.max_age_s
    while #entry.points > 0 and entry.points[1].t < cutoff do
        table.remove(entry.points, 1)
    end
    return true
end

-- 古い標本と、見えなくなった機体を除去する。
-- keep_hex（選択中の機体）は消失後も履歴を残す。
function History:prune(now, keep_hex)
    local cutoff = now - self.max_age_s
    for hex, entry in pairs(self.by_hex) do
        while #entry.points > 0 and entry.points[1].t < cutoff do
            table.remove(entry.points, 1)
        end
        if hex ~= keep_hex
                and (entry.last_t == nil
                    or now - entry.last_t > self.vanish_s
                    or #entry.points == 0) then
            self.by_hex[hex] = nil
            self.count_aircraft = self.count_aircraft - 1
        end
    end
end

-- 機体ごとの最大点数を変更する（軽量モード切替用）。
-- 上限を下げた場合は既存の履歴も古い順に切り捨てる。
function History:set_max_points(max_points)
    max_points = tonumber(max_points)
    if not max_points or max_points < 1 then return end
    self.max_points = math.floor(max_points)
    for _, entry in pairs(self.by_hex) do
        while #entry.points > self.max_points do
            table.remove(entry.points, 1)
        end
    end
end

function History:points(hex)
    local entry = self.by_hex[hex]
    return entry and entry.points or {}
end

function History:last_t(hex)
    local entry = self.by_hex[hex]
    return entry and entry.last_t or nil
end

-- 高度スパークラインの描画用変換。標本列を幅w・高さhの矩形へ
-- 写し、欠測（間隔がgap_s超）で線分列を分ける。補間はしない。
-- 高度のない標本（地上など）は欠測として扱う。
-- Y軸には上下へ余白を取る（高度幅の10%、ただし軸の幅は
-- 最低1000 ft）ため、折れ線が上下枠に張り付かない。
-- 戻り値：{segments={{ {x=,y=},... },...}, min_alt=, max_alt=,
--          axis_min=, axis_max=, t0=, t1=}。
-- min_alt／max_altは実測の最高・最低、axis_*は余白込みの軸範囲。
-- 描ける点が無ければsegmentsは空。
function History.sparkline(points, w, h, gap_s)
    local result = { segments = {} }
    local usable = {}
    for _, p in ipairs(points or {}) do
        if p.alt_ft ~= nil then
            usable[#usable + 1] = p
        end
    end
    if #usable == 0 then return result end
    local t0, t1 = usable[1].t, usable[#usable].t
    local min_alt, max_alt = usable[1].alt_ft, usable[1].alt_ft
    for _, p in ipairs(usable) do
        if p.alt_ft < min_alt then min_alt = p.alt_ft end
        if p.alt_ft > max_alt then max_alt = p.alt_ft end
    end
    result.t0, result.t1 = t0, t1
    result.min_alt, result.max_alt = min_alt, max_alt
    -- 上下に余白を取り、最高・最低点が枠に張り付かないように
    -- する。余白は高度幅の10%を基本とし、軸の幅が1000 ftに
    -- 満たない場合はその分を上下へ均等に足す（水平飛行でも
    -- 線が潰れず、中央に来る）。
    local span = max_alt - min_alt
    local pad = span * 0.10
    if span + 2 * pad < 1000 then
        pad = (1000 - span) / 2
    end
    local axis_min = min_alt - pad
    local axis_max = max_alt + pad
    result.axis_min, result.axis_max = axis_min, axis_max
    span = axis_max - axis_min
    local tspan = t1 - t0
    local segment = nil
    local prev = nil
    for _, p in ipairs(usable) do
        local x
        if tspan > 0 then
            x = math.floor((p.t - t0) / tspan * (w - 1) + 0.5)
        else
            x = math.floor(w / 2)
        end
        local y = math.floor(
            (1 - (p.alt_ft - axis_min) / span) * (h - 1) + 0.5)
        if prev == nil or (gap_s and p.t - prev.t > gap_s) then
            segment = {}
            result.segments[#result.segments + 1] = segment
        end
        segment[#segment + 1] = { x = x, y = y }
        prev = p
    end
    return result
end

return History
