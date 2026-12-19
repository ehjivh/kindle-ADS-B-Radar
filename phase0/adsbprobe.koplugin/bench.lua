-- Phase 0計測：MVTデコード＋レイヤー抽出＋簡略化。
-- ホスト（素のLua）と実機（KOReader LuaJIT）の両方で動く。

local MVT = require("mvt")

local WANTED = {
    WA = true, AdmBdry = true, RdCL = true, RailCL = true, RvrCL = true,
}

-- Phase 0の知見による保持規則：
-- WA：海・海岸（51xx）と湖沼（5231／5233／5242）。河川ポリゴン（5201等）は落とす
-- RdCL：国道、高速自動車国道等、都道府県道のみ
local function keep(layer_name, f)
    if layer_name == "WA" then
        local c = f.vt_code or 0
        return (c >= 5100 and c < 5200) or c == 5231 or c == 5233 or c == 5242
    elseif layer_name == "RdCL" then
        return f.rdctg == "国道" or f.rdctg == "高速自動車国道等"
            or f.rdctg == "都道府県道"
    end
    return true
end

-- 平坦なpts {x1,y1,...}に対する反復版Douglas-Peucker。保持した点数と
-- 新しい平坦配列を返す。
local function simplify(pts, tol)
    local n = #pts / 2
    if n <= 2 then return pts end
    local keep_flag = { [1] = true, [n] = true }
    local stack = { 1, n }
    local tol2 = tol * tol
    while #stack > 0 do
        local last = table.remove(stack)
        local first = table.remove(stack)
        local x1, y1 = pts[first * 2 - 1], pts[first * 2]
        local x2, y2 = pts[last * 2 - 1], pts[last * 2]
        local dx, dy = x2 - x1, y2 - y1
        local len2 = dx * dx + dy * dy
        local max_d2, max_i = 0, nil
        for i = first + 1, last - 1 do
            local px, py = pts[i * 2 - 1], pts[i * 2]
            local d2
            if len2 == 0 then
                d2 = (px - x1) ^ 2 + (py - y1) ^ 2
            else
                local cross = dx * (py - y1) - dy * (px - x1)
                d2 = cross * cross / len2
            end
            if d2 > max_d2 then max_d2, max_i = d2, i end
        end
        if max_i and max_d2 > tol2 then
            keep_flag[max_i] = true
            stack[#stack + 1] = first
            stack[#stack + 1] = max_i
            stack[#stack + 1] = max_i
            stack[#stack + 1] = last
        end
    end
    local out = {}
    for i = 1, n do
        if keep_flag[i] then
            out[#out + 1] = pts[i * 2 - 1]
            out[#out + 1] = pts[i * 2]
        end
    end
    return out
end

local Bench = {}

-- run_one(data, tol)は統計テーブルを返す
function Bench.run_one(data, tol)
    collectgarbage("collect")
    local mem0 = collectgarbage("count")
    local t0 = os.clock()
    local layers, present = MVT.decode(data, WANTED)
    local t1 = os.clock()
    local stats = {
        bytes = #data,
        present = table.concat(present, ","),
        decode_s = t1 - t0,
        features = 0, kept_features = 0,
        points = 0, kept_points = 0, simplified_points = 0,
    }
    for name, layer in pairs(layers) do
        for _, f in ipairs(layer.features) do
            stats.features = stats.features + 1
            local pts = 0
            if f.paths then
                for _, p in ipairs(f.paths) do pts = pts + #p.pts / 2 end
            end
            stats.points = stats.points + pts
            if keep(name, f) then
                stats.kept_features = stats.kept_features + 1
                stats.kept_points = stats.kept_points + pts
                if f.paths then
                    for _, p in ipairs(f.paths) do
                        local s = simplify(p.pts, tol)
                        stats.simplified_points =
                            stats.simplified_points + #s / 2
                    end
                end
            end
        end
    end
    local t2 = os.clock()
    stats.extract_simplify_s = t2 - t1
    stats.mem_kb = collectgarbage("count") - mem0
    return stats
end

return Bench
