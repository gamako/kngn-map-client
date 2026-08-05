# tile fetch visualiser

![Fractional zoom 14→15](docs/zoom.gif)

A [kngn](https://github.com/gamako/kngn) app whose subject is **the fetching**, not
the map — but the payload is **real OpenStreetMap raster tiles** over HTTPS.

[日本語 README](README.ja.md) · [docs](docs/index.md) · [continuous zoom (tech)](docs/continuous-zoom.html)

Initial view: **Shin-Sapporo Station** (~141.47°E, 43.04°N) at zoom 14.
Drag to pan; scroll for fractional zoom (tiles stretch between integer levels;
keypad +/- for ±1).

## Controls

| Input | Effect |
|---|---|
| Mouse drag (on map) | smooth pan |
| Scroll wheel | fractional zoom about cursor (~¼ level / notch) |
| Keypad +/- | zoom ±1 about centre |
| Arrow keys | nudge by one tile |
| Esc | quit |

## Build & run

```bash
cd kngn-map-client
direnv exec ../kngn zig build run          # HTTPS by default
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

- Continuous **640×512** map viewport (fractional zoom; tiles stretch between integer levels)
- FIFO queue strip + counters (needed / queued / inflight / ready / failed, lon/lat/zoom/demand)
- `(c) OpenStreetMap` attribution

Fetch remains **strictly serial FIFO** so the request order stays watchable.

## Continuous zoom (summary)

- Camera zoom is `f64`; OSM fetches stay on integer **demand** zoom (`ceil` while between levels).
- Ready tiles from nearby integer zooms are retained and stretch-blitted as underlay.
- Demand-z wait spinners draw on top without wiping that underlay.
- Queue entries that leave the demand set are pruned before they hit the network.

Details: [docs/continuous-zoom.html](docs/continuous-zoom.html).

## Hot path

Per frame: stretch-blits of on-screen ready tiles (≤128 slots), demand-z spinners, HUD.
HTTPS + PNG decode on a worker thread. No allocation in the frame loop.
