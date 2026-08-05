# OpenStreetMap viewer

[![Zig 0.16](https://img.shields.io/badge/zig-0.16.0-f7a41d)](https://ziglang.org/)
[![platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20Linux%20%7C%20Windows-blue)](https://github.com/gamako/kngn)
[![zig package deps](https://img.shields.io/badge/zig%20package%20deps-1-brightgreen)](build.zig.zon)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

![Fractional zoom 14→15](docs/zoom.gif)

A small [OpenStreetMap](https://www.openstreetmap.org/) raster map viewer built on
[kngn](https://github.com/gamako/kngn). Pan and zoom continuously; tiles load over
HTTPS with a visible serial FIFO queue so you can watch the fetch pipeline.

[日本語](README.ja.md) · [docs](docs/index.md) · [continuous zoom](docs/continuous-zoom.html)

Map data © [OpenStreetMap](https://www.openstreetmap.org/copyright) contributors.

## Controls

| Input | Effect |
|---|---|
| Drag on the map | pan |
| Scroll wheel | fractional zoom about the cursor (~¼ level / notch) |
| Keypad +/- | zoom ±1 about the centre |
| Arrow keys | nudge by one tile |
| Esc | quit |

## Build & run

```bash
cd kngn-map-client
direnv exec ../kngn zig build run          # HTTPS tiles by default
direnv exec ../kngn zig build gate
```

| Variable | Meaning |
|---|---|
| `MAP_CLIENT_MODE` | `https` (default) or `fake` |
| `MAP_CLIENT_CACHE` | cache dir (default `.tile-cache`) |
| `MAP_CLIENT_OFFLINE` | `1` → cache only |

```bash
MAP_CLIENT_MODE=https MAP_CLIENT_CACHE=.tile-cache \
  KNGN_HARNESS_SCRIPT=scripts/smoke-https.txt \
  direnv exec ../kngn zig build run
```

## Layout (780×600)

- **640×512** map viewport with fractional zoom (tiles stretch between integer levels)
- FIFO queue strip + counters (needed / queued / inflight / ready / failed, lon/lat/zoom/demand)
- OSM attribution in the UI

Fetch is **strictly serial FIFO** so request order stays easy to follow.

## Continuous zoom

Camera zoom is continuous (`f64`); OSM still serves integer tile `z`. Ready tiles from
nearby levels stretch as underlay, demand-z wait spinners draw on top, and obsolete
queue entries are dropped before they hit the network.

Details: [docs/continuous-zoom.html](docs/continuous-zoom.html).

## Hot path

Per frame: stretch-blits of on-screen ready tiles (≤128 slots), demand-z spinners, HUD.
HTTPS + PNG decode on a worker thread. No allocation in the frame loop.
