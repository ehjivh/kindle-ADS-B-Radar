#!/usr/bin/env python3
"""Phase 0 probe: OurAirports CSV size, Japan subset, preset verification."""
import collections, csv, io, json, pathlib, time, urllib.request

BASE = pathlib.Path(__file__).parent
PRESETS = ["RJBB", "RJOO", "RJTT", "RJAA", "RJFF", "ROAH"]

def fetch(name):
    url = f"https://davidmegginson.github.io/ourairports-data/{name}"
    req = urllib.request.Request(url, headers={
        "User-Agent": "adsbradar-phase0-probe/0.1 (personal research)"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=60) as resp:
        raw = resp.read(); headers = dict(resp.headers)
    return raw, headers, time.time() - t0

out = {}
data = {}
for name in ["airports.csv", "runways.csv"]:
    raw, headers, elapsed = fetch(name)
    rows = list(csv.DictReader(io.StringIO(raw.decode("utf-8"))))
    data[name] = rows
    out[name] = {"bytes": len(raw), "rows": len(rows),
                 "elapsed_s": round(elapsed, 2),
                 "last_modified": headers.get("Last-Modified"),
                 "etag": headers.get("ETag")}
    print(name, len(raw), "bytes", len(rows), "rows", f"{elapsed:.1f}s",
          headers.get("Last-Modified"))

airports = data["airports.csv"]; runways = data["runways.csv"]
jp = [a for a in airports if a["iso_country"] == "JP"]
out["jp_airports_total"] = len(jp)
out["jp_by_type"] = dict(collections.Counter(a["type"] for a in jp))
keep_types = {"large_airport", "medium_airport", "small_airport"}
keep = [a for a in jp if a["type"] in keep_types]
out["jp_kept"] = len(keep)
out["jp_kept_by_type"] = dict(collections.Counter(a["type"] for a in keep))
keep_idents = {a["ident"] for a in keep}
jp_rwy = [r for r in runways if r["airport_ident"] in keep_idents]
out["jp_runways_kept"] = len(jp_rwy)
out["jp_runways_with_endpoints"] = sum(
    1 for r in jp_rwy if r["le_latitude_deg"] and r["he_latitude_deg"])
out["jp_runways_closed"] = sum(1 for r in jp_rwy if r["closed"] == "1")

# extracted JSON size estimate (fields the plugin needs)
extract = {
    "airports": [{"ident": a["ident"], "name": a["name"], "type": a["type"],
                  "lat": float(a["latitude_deg"]), "lon": float(a["longitude_deg"]),
                  "iata": a["iata_code"], "municipality": a["municipality"]}
                 for a in keep],
    "runways": [{"airport": r["airport_ident"], "le": r["le_ident"],
                 "he": r["he_ident"],
                 "le_lat": float(r["le_latitude_deg"]) if r["le_latitude_deg"] else None,
                 "le_lon": float(r["le_longitude_deg"]) if r["le_longitude_deg"] else None,
                 "he_lat": float(r["he_latitude_deg"]) if r["he_latitude_deg"] else None,
                 "he_lon": float(r["he_longitude_deg"]) if r["he_longitude_deg"] else None,
                 "length_ft": r["length_ft"], "closed": r["closed"]}
                for r in jp_rwy],
}
blob = json.dumps(extract, ensure_ascii=False, separators=(",", ":")).encode()
out["extract_json_bytes"] = len(blob)

out["presets"] = {}
for ident in PRESETS:
    row = next((a for a in airports if a["ident"] == ident), None)
    out["presets"][ident] = None if row is None else {
        "name": row["name"], "lat": float(row["latitude_deg"]),
        "lon": float(row["longitude_deg"]), "type": row["type"]}
    print(ident, out["presets"][ident])

(BASE / "airports.json").write_text(json.dumps(out, ensure_ascii=False, indent=1))
print(json.dumps(out, ensure_ascii=False, indent=1))
