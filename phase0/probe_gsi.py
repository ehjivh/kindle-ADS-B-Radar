#!/usr/bin/env python3
"""Phase 0 probe: GSI optimal vector tiles around Misato Observatory / KIX."""
import collections, gzip, json, math, pathlib, time, urllib.request

BASE = pathlib.Path(__file__).parent
CENTER = (34.144528, 135.406139)  # Misato Observatory
RANGES = [(10, 11), (30, 10), (50, 10), (100, 9), (200, 8)]

def tile_xy(lat, lon, z):
    n = 2 ** z
    x = int((lon + 180.0) / 360.0 * n)
    lat_r = math.radians(lat)
    y = int((1.0 - math.asinh(math.tan(lat_r)) / math.pi) / 2.0 * n)
    return x, y

def tiles_for_range(lat, lon, km, z):
    dlat = km / 111.32
    dlon = km / (111.32 * math.cos(math.radians(lat)))
    x0, y1 = tile_xy(lat - dlat, lon - dlon, z)
    x1, y0 = tile_xy(lat + dlat, lon + dlon, z)
    return [(z, x, y) for x in range(x0, x1 + 1) for y in range(y0, y1 + 1)]

# --- minimal protobuf / MVT parsing ---
def read_varint(buf, pos):
    result = 0; shift = 0
    while True:
        b = buf[pos]; pos += 1
        result |= (b & 0x7F) << shift
        if not (b & 0x80):
            return result, pos
        shift += 7

def iter_fields(buf):
    pos = 0; n = len(buf)
    while pos < n:
        key, pos = read_varint(buf, pos)
        field, wire = key >> 3, key & 7
        if wire == 0:
            val, pos = read_varint(buf, pos); yield field, wire, val
        elif wire == 2:
            length, pos = read_varint(buf, pos)
            yield field, wire, buf[pos:pos + length]; pos += length
        elif wire == 5:
            yield field, wire, buf[pos:pos + 4]; pos += 4
        elif wire == 1:
            yield field, wire, buf[pos:pos + 8]; pos += 8
        else:
            raise ValueError(f"bad wire type {wire}")

def parse_value(buf):
    for field, wire, val in iter_fields(buf):
        if field == 1: return val.decode("utf-8", "replace")
        if field == 2: return struct_f(val)
        if field == 3: return struct_d(val)
        if field in (4, 5): return val
        if field == 6: return (val >> 1) ^ -(val & 1)
        if field == 7: return bool(val)
    return None

import struct
def struct_f(b): return struct.unpack("<f", b)[0]
def struct_d(b): return struct.unpack("<d", b)[0]

def parse_layer(buf):
    name = None; keys = []; values = []; features = []; extent = 4096
    for field, wire, val in iter_fields(buf):
        if field == 1: name = val.decode()
        elif field == 2: features.append(val)
        elif field == 3: keys.append(val.decode())
        elif field == 4: values.append(parse_value(val))
        elif field == 5: extent = val
    vt_codes = collections.Counter()
    geom_cmds = 0; geom_points = 0; types = collections.Counter()
    for fbuf in features:
        tags = []; geom = []; ftype = 0
        for field, wire, val in iter_fields(fbuf):
            if field == 2:  # packed or repeated tags
                if isinstance(val, int):
                    tags.append(val)
                else:
                    pos = 0
                    while pos < len(val):
                        v, pos = read_varint(val, pos); tags.append(v)
            elif field == 3: ftype = val
            elif field == 4:
                if isinstance(val, int):
                    geom.append(val)
                else:
                    pos = 0
                    while pos < len(val):
                        v, pos = read_varint(val, pos); geom.append(v)
        types[ftype] += 1
        for i in range(0, len(tags) - 1, 2):
            if keys[tags[i]] == "vt_code":
                vt_codes[str(values[tags[i + 1]])] += 1
        i = 0
        while i < len(geom):
            cmd = geom[i] & 7; count = geom[i] >> 3; i += 1
            geom_cmds += 1; geom_points += count; i += count * 2
    return {"name": name, "extent": extent, "features": len(features),
            "types": dict(types), "geom_points": geom_points,
            "vt_code": dict(vt_codes.most_common())}

def parse_tile(data):
    layers = {}
    for field, wire, val in iter_fields(data):
        if field == 3:
            layer = parse_layer(val)
            layers[layer["name"]] = layer
    return layers

def fetch(url):
    req = urllib.request.Request(url, headers={
        "User-Agent": "adsbradar-phase0-probe/0.1 (personal research)",
        "Accept-Encoding": "gzip"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read()
        headers = dict(resp.headers)
        status = resp.status
    elapsed = time.time() - t0
    body = gzip.decompress(raw) if headers.get("Content-Encoding") == "gzip" else raw
    return status, headers, raw, body, elapsed

def main():
    wanted = {}
    for km, z in RANGES:
        tiles = tiles_for_range(*CENTER, km, z)
        wanted[km] = tiles
        print(f"range {km}km z{z}: {len(tiles)} tiles")
    uniq = sorted({t for tiles in wanted.values() for t in tiles})
    print(f"unique tiles: {len(uniq)}")
    results = {}
    for z, x, y in uniq:
        url = f"https://cyberjapandata.gsi.go.jp/xyz/optimal_bvmap-v1/{z}/{x}/{y}.pbf"
        try:
            status, headers, raw, body, elapsed = fetch(url)
        except Exception as e:
            results[f"{z}/{x}/{y}"] = {"error": str(e)}
            print(z, x, y, "ERROR", e); continue
        (BASE / "tiles" / f"{z}_{x}_{y}.pbf").write_bytes(body)
        t0 = time.time()
        layers = parse_tile(body)
        parse_ms = (time.time() - t0) * 1000
        results[f"{z}/{x}/{y}"] = {
            "status": status, "wire_bytes": len(raw), "body_bytes": len(body),
            "elapsed_s": round(elapsed, 3), "parse_ms_python": round(parse_ms, 1),
            "headers": {k: headers.get(k) for k in
                        ["Content-Type", "Content-Encoding", "ETag",
                         "Last-Modified", "Cache-Control", "Content-Length"]},
            "layers": {name: {"features": l["features"],
                              "geom_points": l["geom_points"],
                              "extent": l["extent"],
                              "vt_code": l["vt_code"]}
                       for name, l in layers.items()},
        }
        print(z, x, y, status, len(raw), "->", len(body),
              "layers", len(layers), f"{elapsed:.2f}s")
        time.sleep(0.2)
    out = {"center": CENTER, "ranges": {str(k): [list(t) for t in v]
                                        for k, v in wanted.items()},
           "tiles": results}
    (BASE / "gsi_tiles.json").write_text(json.dumps(out, ensure_ascii=False, indent=1))
    print("wrote gsi_tiles.json")

if __name__ == "__main__":
    main()
