#!/usr/bin/env python3
"""Phase 0 probe: adsb.fi radius endpoint at each radar range."""
import json, math, pathlib, statistics, time, urllib.request

BASE = pathlib.Path(__file__).parent
LAT, LON = 34.145, 135.406  # rounded to 3 decimals, as spec requires
RANGES_KM = [10, 30, 50, 100, 200]

def fetch(dist_nm):
    url = f"https://opendata.adsb.fi/api/v3/lat/{LAT}/lon/{LON}/dist/{dist_nm}"
    req = urllib.request.Request(url, headers={
        "User-Agent": "adsbradar-phase0-probe/0.1 (personal, non-commercial)"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read(); status = resp.status
        headers = dict(resp.headers)
    return url, status, headers, raw, time.time() - t0

def haversine_km(lat1, lon1, lat2, lon2):
    p = math.radians
    a = (math.sin(p(lat2 - lat1) / 2) ** 2
         + math.cos(p(lat1)) * math.cos(p(lat2)) * math.sin(p(lon2 - lon1) / 2) ** 2)
    return 6371.0 * 2 * math.asin(math.sqrt(a))

results = {}
for km in RANGES_KM:
    dist_nm = min(250, math.ceil(km / 1.852) + 2)
    url, status, headers, raw, elapsed = fetch(dist_nm)
    data = json.loads(raw)
    ac = data.get("ac") or []
    with_pos = [a for a in ac if a.get("lat") is not None and a.get("lon") is not None]
    ground = [a for a in ac if a.get("alt_baro") == "ground"]
    seen_pos = [a["seen_pos"] for a in with_pos if a.get("seen_pos") is not None]
    in_range = [a for a in with_pos
                if haversine_km(34.144528, 135.406139, a["lat"], a["lon"]) <= km]
    results[str(km)] = {
        "dist_nm": dist_nm, "status": status, "bytes": len(raw),
        "elapsed_s": round(elapsed, 3),
        "aircraft": len(ac), "with_position": len(with_pos),
        "in_display_range": len(in_range), "ground": len(ground),
        "seen_pos_median_s": statistics.median(seen_pos) if seen_pos else None,
        "seen_pos_max_s": max(seen_pos) if seen_pos else None,
        "now": data.get("now"), "total": data.get("total"),
        "headers": {k: headers.get(k) for k in
                    ["Content-Type", "Content-Encoding", "Cache-Control"]},
        "sample_keys": sorted(ac[0].keys()) if ac else [],
    }
    print(km, "km dist", dist_nm, "NM status", status, len(raw), "bytes",
          f"{elapsed:.2f}s", "ac", len(ac), "pos", len(with_pos),
          "in_range", len(in_range), "ground", len(ground))
    time.sleep(1.5)  # stay well under 1 req/s

(BASE / "adsb.json").write_text(json.dumps(results, ensure_ascii=False, indent=1))
print("wrote adsb.json")
