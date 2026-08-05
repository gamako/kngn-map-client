# tile fetch visualiser

A [kngn](https://github.com/gamako/kngn) app whose subject is **the fetching**, not
the map — but the payload is **real OpenStreetMap raster tiles** over HTTPS.

Initial view: **Shin-Sapporo Station** (~141.47°E, 43.04°N) at zoom 14.
Drag to pan, scroll wheel (or keypad +/-) to zoom — continuous camera.

Intent: [`PLAN_tile_fetch_visualiser.md`](PLAN_tile_fetch_visualiser.md).

## Controls

| Input | Effect |
|---|---|
| Mouse drag (on map) | smooth pan |
| Scroll wheel | zoom about cursor |
| Keypad +/- | zoom about centre |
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

- Continuous **640×512** map viewport (tiles float under the camera)
- FIFO queue strip + counters (needed / queued / inflight / ready / failed, lon/lat/zoom)
- `(c) OpenStreetMap` attribution

Fetch remains **strictly serial FIFO** so the request order stays watchable.

## Hot path

Per frame: clipped blits of on-screen tiles (≤48 slots), spinners, HUD.
HTTPS + PNG decode on a worker thread. No allocation in the frame loop.
