# Kindle ADS-B Radar (`adsbradar.koplugin`)

KOReader plugin that shows aircraft around an arbitrary center coordinate
or one of several registered preset airspaces, on an E-Ink radar screen
with a background map generated on-device from the Geospatial Information
Authority of Japan (GSI) optimized vector tiles.

Status: specification and Phase 0 probe. Implementation has not started.

- Specification: [SPEC.md](SPEC.md) (Japanese)
- Phase 0 probe report: [phase0/REPORT.md](phase0/REPORT.md) (Japanese)
- Device probe plugin: `phase0/adsbprobe.koplugin/`

## Data sources and terms

This repository contains code only. No map tiles, aircraft data, route
data, or airport datasets are bundled; each user fetches data from the
original sources under their terms.

- Map: GSI optimized vector tiles. Attribution is shown on screen.
- Aircraft: adsb.fi Open Data. Personal, non-commercial use only, with
  attribution. Do not use this plugin for commercial purposes or for
  public display at a facility.
- Route estimates: adsbdb.com. Shown as estimates only; route data is
  not copied or redistributed.
- Airports/runways: OurAirports (public domain), extracted by the user.

## License

MIT License. See [LICENSE](LICENSE). The license covers the code only;
each data source remains under its own terms.
