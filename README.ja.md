# OpenStreetMap ビューアー

[![Zig 0.16](https://img.shields.io/badge/zig-0.16.0-f7a41d)](https://ziglang.org/)
[![platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20Linux%20%7C%20Windows-blue)](https://github.com/gamako/kngn)
[![zig package deps](https://img.shields.io/badge/zig%20package%20deps-1-brightgreen)](build.zig.zon)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

![連続ズーム 14→15](docs/zoom.gif)

[kngn](https://github.com/gamako/kngn) 上の小さな
[OpenStreetMap](https://www.openstreetmap.org/) ラスタ地図ビューアー。
パンと連続ズームができ、HTTPS でタイルを取りつつ直列 FIFO キューを画面に出して
取得の流れも見える。

[English](README.md) · [docs](docs/index.md) · [連続ズーム](docs/continuous-zoom.ja.html)

地図データ © [OpenStreetMap](https://www.openstreetmap.org/copyright) contributors.

## 操作

| 入力 | 効果 |
|---|---|
| 地図上ドラッグ | パン |
| スクロールホイール | カーソル中心の少数ズーム（約 1/4 段） |
| キーパッド +/- | 中央基準で ±1 |
| 矢印キー | タイル1枚分ずらす |
| Esc | 終了 |

## ビルドと実行

```bash
cd kngn-map-client
direnv exec ../kngn zig build run          # 既定は HTTPS タイル
direnv exec ../kngn zig build gate
```

| 変数 | 意味 |
|---|---|
| `MAP_CLIENT_MODE` | `https`（既定）または `fake` |
| `MAP_CLIENT_CACHE` | キャッシュディレクトリ（既定 `.tile-cache`） |
| `MAP_CLIENT_OFFLINE` | `1` → キャッシュのみ |

```bash
MAP_CLIENT_MODE=https MAP_CLIENT_CACHE=.tile-cache \
  KNGN_HARNESS_SCRIPT=scripts/smoke-https.txt \
  direnv exec ../kngn zig build run
```

## レイアウト（780×600）

- 少数ズーム対応の **640×512** 地図ビュー
- FIFO キュー帯とカウンタ（needed / queued / inflight / ready / failed、lon/lat/zoom/demand）
- UI 上の OSM 帰属表示

取得は**厳格な直列 FIFO**のままなので、要求順が追いやすい。

## 連続ズーム

カメラズームは連続（`f64`）。OSM のタイル `z` は整数のまま。
近い z の ready を stretch して下地にし、demand z の待ちスピナーを重ね、
需要外のキューは通信前に落とす。

詳細: [docs/continuous-zoom.ja.html](docs/continuous-zoom.ja.html)。

## ホットパス

フレーム毎: 画面上 ready の stretch blit（≤128 スロット）、demand z スピナー、HUD。
HTTPS と PNG 復号はワーカー。フレームループ内アロケーションなし。
