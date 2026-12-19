#!/usr/bin/env python3
"""OurAirportsのCSVから日本国内の空港・滑走路を抽出してJSON化する。

adsbradar.kopluginの空港・滑走路オーバーレイ（仕様書4.6）用の
データ作成スクリプトである。コードのみ配布（決定D-01）のため、
空港データセットはリポジトリにもリリースにも同梱しない。
利用者がPCでこのスクリプトを実行し、生成した airports_jp.json を
USB接続で端末の koreader/settings/adsbradar/ へ配置する。

収録範囲は日本国内（iso_country = JP）の large_airport／
medium_airport／small_airport とし、閉鎖空港（type = closed）、
ヘリポート、水上飛行場、気球場は含めない。滑走路は収録空港に
属するものを全て含め、閉鎖フラグと両端座標の有無を保持する
（表示側で閉鎖滑走路と両端座標の無い滑走路を除外する）。

出典：OurAirports（https://ourairports.com/data/、パブリックドメイン）。
"""

import argparse
import csv
import datetime
import io
import json
import pathlib
import sys
import urllib.request

# OurAirportsデータの配布元（GitHub Pages上のCSV）。
BASE_URL = "https://davidmegginson.github.io/ourairports-data/"
USER_AGENT = "adsbradar-extract-airports/0.3 (personal, non-commercial)"

# 収録する空港種別。closed（閉鎖空港）は含めない。
KEEP_TYPES = {"large_airport", "medium_airport", "small_airport"}


def download_csv(name):
    """配布元からCSVをダウンロードして行のリストを返す。"""
    url = BASE_URL + name
    print(f"ダウンロード中: {url}", file=sys.stderr)
    request = urllib.request.Request(
        url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(request, timeout=120) as response:
        raw = response.read()
    print(f"  {name}: {len(raw)} バイト", file=sys.stderr)
    return list(csv.DictReader(io.StringIO(raw.decode("utf-8"))))


def read_csv(path):
    """ローカルのCSVファイルを行のリストとして読む。"""
    text = pathlib.Path(path).read_text(encoding="utf-8")
    return list(csv.DictReader(io.StringIO(text)))


def to_float(value):
    """空文字や不正値をNoneにする浮動小数点変換。"""
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def to_int(value):
    """空文字や不正値をNoneにする整数変換。"""
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return None


def round6(value):
    """座標を小数第6位へ丸める（Noneはそのまま）。"""
    return None if value is None else round(value, 6)


def extract(airport_rows, runway_rows, country="JP"):
    """CSV行から抽出結果（メタ情報・空港・滑走路）を組み立てる。"""
    airports = []
    for row in airport_rows:
        if row.get("iso_country") != country:
            continue
        if row.get("type") not in KEEP_TYPES:
            continue
        lat = to_float(row.get("latitude_deg"))
        lon = to_float(row.get("longitude_deg"))
        ident = (row.get("ident") or "").strip()
        if not ident or lat is None or lon is None:
            continue
        airports.append({
            "ident": ident,
            "name": (row.get("name") or "").strip(),
            "type": row.get("type"),
            "lat": round6(lat),
            "lon": round6(lon),
            "iata": (row.get("iata_code") or "").strip(),
            "municipality": (row.get("municipality") or "").strip(),
        })
    airports.sort(key=lambda a: a["ident"])
    keep_idents = {a["ident"] for a in airports}

    runways = []
    for row in runway_rows:
        if row.get("airport_ident") not in keep_idents:
            continue
        runways.append({
            "airport": row.get("airport_ident"),
            "le": (row.get("le_ident") or "").strip(),
            "he": (row.get("he_ident") or "").strip(),
            "le_lat": round6(to_float(row.get("le_latitude_deg"))),
            "le_lon": round6(to_float(row.get("le_longitude_deg"))),
            "he_lat": round6(to_float(row.get("he_latitude_deg"))),
            "he_lon": round6(to_float(row.get("he_longitude_deg"))),
            "length_ft": to_int(row.get("length_ft")),
            "closed": (row.get("closed") or "").strip() == "1",
        })
    runways.sort(key=lambda r: (r["airport"], r["le"], r["he"]))

    with_endpoints = sum(
        1 for r in runways
        if r["le_lat"] is not None and r["he_lat"] is not None)
    return {
        "meta": {
            "source": "OurAirports (https://ourairports.com/data/)",
            "license": "public domain",
            "generated_at": datetime.date.today().isoformat(),
            "country": country,
            "airport_count": len(airports),
            "runway_count": len(runways),
            "runway_with_endpoints_count": with_endpoints,
        },
        "airports": airports,
        "runways": runways,
    }


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="OurAirportsのCSVから日本国内の空港・滑走路を"
                    "抽出し、adsbradar用の airports_jp.json を生成する。",
        epilog="生成したJSONはUSB接続で端末の "
               "koreader/settings/adsbradar/airports_jp.json へ"
               "配置する。データは同梱配布しない（コードのみ配布）。")
    parser.add_argument(
        "--airports", metavar="PATH",
        help="airports.csv のローカルパス（省略時はダウンロード）")
    parser.add_argument(
        "--runways", metavar="PATH",
        help="runways.csv のローカルパス（省略時はダウンロード）")
    parser.add_argument(
        "--output", metavar="PATH", default="airports_jp.json",
        help="出力先JSONのパス（既定: airports_jp.json）")
    parser.add_argument(
        "--country", metavar="CC", default="JP",
        help="対象国コード（iso_country、既定: JP）")
    args = parser.parse_args(argv)

    airport_rows = (read_csv(args.airports) if args.airports
                    else download_csv("airports.csv"))
    runway_rows = (read_csv(args.runways) if args.runways
                   else download_csv("runways.csv"))

    result = extract(airport_rows, runway_rows, country=args.country)
    blob = json.dumps(result, ensure_ascii=False,
                      separators=(",", ":")).encode("utf-8")
    pathlib.Path(args.output).write_bytes(blob)

    meta = result["meta"]
    print(f"空港 {meta['airport_count']}件、"
          f"滑走路 {meta['runway_count']}本"
          f"（両端座標あり {meta['runway_with_endpoints_count']}本）を"
          f"抽出した。")
    print(f"出力: {args.output}（{len(blob)} バイト、"
          f"生成日 {meta['generated_at']}）")
    print("端末の koreader/settings/adsbradar/airports_jp.json へ"
          "配置すること。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
