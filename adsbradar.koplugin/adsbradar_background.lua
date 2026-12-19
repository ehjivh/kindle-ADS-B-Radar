--[[--
Background cache for adsbradar (SPEC 4.4).

Design choice: instead of a packed 4-bit bitmap, the persistent
background is stored as a list of horizontal spans
(y, x, width, gray4). Reasons:
  * Reading pixels back from a KOReader Blitbuffer is not an API
    this plugin can rely on (paintLine already proved absent on
    device), while spans are recorded during rendering itself.
  * Backgrounds are mostly flat (sea fill, thin lines), so spans
    compress well and repaint with paintRect calls only.
  * The format is text and inspectable.
In-session, main.lua additionally keeps an offscreen Blitbuffer
and blits it when blitFrom is available; spans are the fallback
and the persistent form. Entries are capped (MAX_ENTRIES, LRU)
and each file is size-capped; oversized backgrounds are simply
not cached.
--]]--

local Background = {}

Background.MAX_ENTRIES = 10
Background.MAX_FILE_BYTES = 2 * 1024 * 1024

-- Gray levels used by the renderer, as 4-bit values (0=black,
-- 15=white). main.lua maps these to Blitbuffer colors.
Background.GRAY = {
    water_fill = 12,
    coast = 4,
    lake = 8,
    admin = 9,
    river = 8,
    rail = 6,
    road = 10,
}

-- Cache key: profile identity + center + range + effective layer
-- signature + pixel size. Any change produces a different key, so
-- stale backgrounds are never shown for edited profiles.
function Background.key(profile, range_km, layer_sig, size_px)
    return string.format("%s|%.6f,%.6f|%d|%s|%d",
        profile.id, profile.lat, profile.lon,
        range_km, layer_sig, size_px)
end

-- Filesystem-safe file name for a key (simple hash; collisions
-- only cost a regeneration because the key is stored in the file
-- header and verified on load).
function Background.file_name(key)
    local h1, h2 = 5381, 0
    for i = 1, #key do
        h1 = (h1 * 33 + key:byte(i)) % 4294967296
        h2 = (h2 * 31 + key:byte(i)) % 4294967296
    end
    return string.format("bg_%08x%08x.adbg", h1, h2)
end

-- Merge spans: sort by (y, gray, x), merge overlapping/adjacent
-- spans of the same row and gray. Input spans are tables
-- {y=, x=, w=, g=}; returns a new list sorted by (y, x).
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

-- Returns spans, meta, or nil + error.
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
-- LRU index: list of {file=, key=, used=epoch}, most recent last.
-- Stored as text lines "used<TAB>file<TAB>key".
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

-- Touch (or add) an entry; returns the pruned list and a list of
-- evicted entries whose files the caller should delete.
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
