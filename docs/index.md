# docs/

Screenshots and notes for the tile-fetch visualiser.

## Animation

![Fractional zoom](zoom.gif)

`zoom.gif` — continuous zoom from 14.00 → 15.00. Old tiles stretch under the camera while demand-z (15) wait spinners sit on top; the FIFO queue strip shows z15 ids. Captured with `scripts/capture-zoom-gif.txt`.

## Stills

| File | What it shows |
|---|---|
| [`shin_sapporo.png`](shin_sapporo.png) | Settled HTTPS view at zoom 14, Shin-Sapporo Station. Baseline layout: map + FIFO strip + counters. |
| [`zoom_fractional.png`](zoom_fractional.png) | Mid fractional zoom (`z=14.25`, `demand=15`). Stretched z14 underlay with z15 spinner grid and queue chips — the behaviour continuous zoom is meant to demonstrate. |
| [`shin_sapporo_pan.png`](shin_sapporo_pan.png) | After a pixel pan: camera moved, tiles still continuous under the viewport. |
| [`shin_sapporo_z15.png`](shin_sapporo_z15.png) | Settled at integer zoom 15 after the fractional climb (detail tiles filled in). |
| [`failed.png`](failed.png) | Fake-mode fault injection: red ✕ tile + in-flight spinner. Documents the serial-FIFO failure path (`action fault`). Older HUD chrome; the state machine is the same. |

## Technical write-ups

- [Continuous zoom (English)](continuous-zoom.html)
- [連続ズーム（日本語）](continuous-zoom.ja.html)
