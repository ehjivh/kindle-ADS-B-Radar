--[[--
端末判定と軽量モードの純粋ロジック（仕様書2章・6.5章）。

基準パネルはPW3横置き1448x1072・300ppiである。無印Kindle
第7世代（横置き800x600・167ppi）では、レイアウト位置は
ピクセル比（約0.55倍）で縮む一方、フォントサイズはポイント
指定でありKOReaderがパネルDPIで換算するため、そのままでは
文字だけが二重に縮む。そこでフォントのポイント数には
300/DPI倍の補正を掛け、物理的な文字サイズを基準パネルと
同等にする（astroframe／netprobeと同じ方式）。位置・行高・
ボタン寸法は従来どおりピクセル比で縮める。

軽量モードはフォント補正とは独立である。補正はDPIだけで
決まり手動OFFでも効く。軽量モードは取得・描画・照会の
負荷を落とすためのもので、自動（既定）では低解像度端末で
有効になり、設定でON／OFFへ手動固定できる。

KOReaderへの依存はなく、ホスト側でテスト可能である。
--]]

local DeviceLogic = {}

-- 基準パネル（PW3）のDPIと寸法。
DeviceLogic.REFERENCE_DPI = 300
DeviceLogic.REFERENCE_W = 1448
DeviceLogic.REFERENCE_H = 1072

-- 軽量モード時の下限・上限（仕様書6.5章）。
DeviceLogic.LIGHT_INTERVAL_MAINS = 30 -- 秒
DeviceLogic.LIGHT_INTERVAL_BATTERY = 60 -- 秒
DeviceLogic.LIGHT_MAX_LABELS = 10
DeviceLogic.LIGHT_HISTORY_POINTS = 120
DeviceLogic.LIGHT_FULL_REFRESH = 60 -- 取得回数ごと
DeviceLogic.LIGHT_NEARBY_ROUTE_DELAY = 0.3 -- 秒
-- 背景生成時の画面座標系での追加簡略化の許容誤差（ピクセル）。
DeviceLogic.LIGHT_BG_SIMPLIFY_TOL_PX = 2
-- ラベル衝突回避のオフセット候補の段階数（通常は7段階）。
DeviceLogic.LIGHT_LABEL_STEPS = 1
DeviceLogic.FULL_LABEL_STEPS = 7
-- 空港オーバーレイのラベル上限（軽量時。通常は
-- adsbradar_airportsのMAX_LABELS）。
DeviceLogic.LIGHT_AIRPORT_LABELS = {
    code = 20, name = 12, runway = 7,
}

-- 端末からDPIが取れない場合の解像度からの推定。
-- 800x600級は167ppi、1024x768級は212ppi、それ以上は
-- 基準の300ppiとする。寸法が不明（0やnil）な場合は
-- 基準パネルとみなし、文字を拡大しない（PW3で壊さない）。
function DeviceLogic.estimate_dpi(width, height)
    local long = math.max(width or 0, height or 0)
    if long <= 0 then return DeviceLogic.REFERENCE_DPI end
    if long <= 1000 then return 167 end
    if long <= 1200 then return 212 end
    return DeviceLogic.REFERENCE_DPI
end

-- 低解像度端末かどうか。画面長辺1000px未満を主信号とし、
-- モデル名にBasicを含む場合（大文字小文字を問わない）も
-- 低解像度とみなす。寸法もモデル名も不明な場合はfalse
-- （通常モード）とし、未知の端末で軽量化を誤発動させない。
function DeviceLogic.is_low_res(width, height, model)
    local long = math.max(width or 0, height or 0)
    if long > 0 and long < 1000 then
        return true
    end
    if type(model) == "string"
            and model:lower():find("basic", 1, true) then
        return true
    end
    return false
end

-- 設定値（"auto"／"on"／"off"）を実効の軽量モードへ解決
-- する。不明な値は"auto"として扱う。手動設定は自動判定に
-- 優先する。
function DeviceLogic.light_mode(setting, width, height, model)
    if setting == "on" then return true end
    if setting == "off" then return false end
    return DeviceLogic.is_low_res(width, height, model)
end

-- 設定行の表示値。自動の場合は現在の実効状態を添える。
function DeviceLogic.setting_label(setting, active)
    if setting == "on" then return "ON" end
    if setting == "off" then return "OFF" end
    return active and "自動（現在ON）" or "自動（現在OFF）"
end

-- 端末情報の表示値（自動ON／自動OFF／手動ON／手動OFF）。
function DeviceLogic.state_label(setting, active)
    if setting == "on" then return "手動ON" end
    if setting == "off" then return "手動OFF" end
    return active and "自動ON" or "自動OFF"
end

-- フォントのポイント数へ掛けるDPI補正倍率。呼び出し側は
-- 名目サイズ×レイアウト倍率を渡し、ここで300/DPI倍して
-- 物理サイズを基準パネルへ揃える（800x600・167ppiでは
-- 0.55×300/167≒0.99で名目ポイント数に戻る）。
-- 上限1.8倍で極端な低DPIでも溢れさせず、下限1倍で
-- 300ppi以上（PW3を含む）では従来と完全に同じにする。
-- DPI不明時は1倍（補正なし）。
function DeviceLogic.font_factor(dpi)
    dpi = tonumber(dpi)
    if not dpi or dpi <= 0 then return 1 end
    local factor = DeviceLogic.REFERENCE_DPI / dpi
    if factor < 1 then return 1 end
    if factor > 1.8 then return 1.8 end
    return factor
end

-- レイアウト倍率（基準パネルに対するピクセル比）。
function DeviceLogic.layout_scale(width, height)
    if not width or not height or width <= 0 or height <= 0 then
        return 1
    end
    return math.min(width / DeviceLogic.REFERENCE_W,
        height / DeviceLogic.REFERENCE_H)
end

-- 名目フォントサイズに対する実効ポイント数。
-- 物理サイズの比は、この値にDPI/300を掛けたものになる。
function DeviceLogic.font_point_size(nominal, width, height, dpi)
    return nominal * DeviceLogic.layout_scale(width, height)
        * DeviceLogic.font_factor(dpi)
end

-- 取得間隔。軽量時は設定値によらず下限を上げる
-- （常時給電30秒、電池60秒）。手動更新は別経路であり、
-- ここでは制限しない。
function DeviceLogic.polling_interval(setting_s, power_mode, light)
    local interval = tonumber(setting_s)
        or (power_mode == "mains" and 20 or 60)
    if not light then return interval end
    local floor_s = power_mode == "mains"
        and DeviceLogic.LIGHT_INTERVAL_MAINS
        or DeviceLogic.LIGHT_INTERVAL_BATTERY
    return math.max(interval, floor_s)
end

-- 航空機ラベルの最大数。軽量時は10件で頭打ちにする
-- （0件設定はそのまま尊重する）。
function DeviceLogic.label_cap(max_labels, light)
    local cap = tonumber(max_labels) or 20
    if light then
        cap = math.min(cap, DeviceLogic.LIGHT_MAX_LABELS)
    end
    return cap
end

-- 空港オーバーレイのラベル上限。軽量時は方式ごとに減らす。
-- 滑走路線そのものは減らさない（呼び出し側で線は描く）。
function DeviceLogic.airport_label_cap(mode, full_cap, light)
    if not light then return full_cap end
    return DeviceLogic.LIGHT_AIRPORT_LABELS[mode] or full_cap
end

-- 高度履歴の機体ごとの最大点数。
function DeviceLogic.history_max_points(light)
    return light and DeviceLogic.LIGHT_HISTORY_POINTS or 240
end

-- 全面リフレッシュの周期（取得回数）。部分更新は不変。
function DeviceLogic.full_refresh_period(light)
    return light and DeviceLogic.LIGHT_FULL_REFRESH or 30
end

-- 近傍推定の行経路照会を1件終えてから次を始めるまでの
-- 間隔（秒）。通常時は0（従来どおり即時に次へ進む）。
function DeviceLogic.nearby_route_delay(light)
    return light and DeviceLogic.LIGHT_NEARBY_ROUTE_DELAY or 0
end

-- ラベル衝突回避のオフセット候補の段階数。
function DeviceLogic.label_candidate_steps(light)
    return light and DeviceLogic.LIGHT_LABEL_STEPS
        or DeviceLogic.FULL_LABEL_STEPS
end

return DeviceLogic
