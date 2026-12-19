# Kindle ADS-B Radar (`adsbradar.koplugin`)

KOReader plugin that shows aircraft around an arbitrary center coordinate
or one of several registered preset airspaces, on an E-Ink radar screen
with a background map generated on-device from the Geospatial Information
Authority of Japan (GSI) optimized vector tiles.

Status: Phase 1 (MVP) implemented, v0.1.0. Host unit tests and a
KOReader-mock smoke test pass; **on-device behavior is not yet verified**
for this version. Phase 0 measurements (tile structure, on-device MVT
decode and line drawing) are recorded in
[phase0/REPORT.md](phase0/REPORT.md).

- Specification: [SPEC.md](SPEC.md) (Japanese)
- Phase 0 probe report: [phase0/REPORT.md](phase0/REPORT.md) (Japanese)
- Device probe plugin: `phase0/adsbprobe.koplugin/`

## Install

1. Copy the `adsbradar.koplugin` folder into KOReader's `plugins/`
   directory on the device.
2. Restart KOReader.
3. Open **ADS-B Radar** from the tools menu.

The radar opens in landscape. Aircraft appear once Wi-Fi is connected.
**The background map is empty until you run a map update** from
Settings → 地図 → 現在の空域の地図を更新 (or 全空域の地図を更新).
Tiles are fetched from GSI, extracted and simplified on the device,
and cached under `koreader/settings/adsbradar/` together with
`profiles.json` (editable on a PC over USB) and `settings.lua`.
Nothing is downloaded automatically.

Phase 1 includes airspace profiles (8 built-in presets plus arbitrary
coordinates), map update with ETag differential checks, the radar
screen, and settings. Flight detail, route estimates, airport overlay,
self-update, and ISS display are not included.

## Data sources and terms

This repository contains code only. No map tiles, aircraft data, route
data, or airport datasets are bundled; each user fetches data from the
original sources under their terms.

- Map: GSI optimized vector tiles, processed and displayed with
  on-screen attribution.
- Aircraft: adsb.fi Open Data. Personal, non-commercial use only, with
  attribution. Do not use this plugin for commercial purposes or for
  public display at a facility.
- Route estimates (later phase): adsbdb.com. Shown as estimates only;
  route data is not copied or redistributed.
- Airports/runways (later phase): OurAirports (public domain),
  extracted by the user.

## Tests

Host tests (pure Lua modules, no KOReader needed):

```sh
pip install lupa
python3 tests/run_tests.py    # unit tests
python3 tests/run_smoke.py    # KOReader-mock smoke test
```

## License

MIT License. See [LICENSE](LICENSE). The license covers the code only;
each data source remains under its own terms.
