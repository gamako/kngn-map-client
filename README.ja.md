# tile fetch visualiser

![連続ズーム 14→15](docs/zoom.gif)

[kngn](https://github.com/gamako/kngn) 上のアプリ。主役は**地図そのものではなく取得の様子**だが、
中身は HTTPS 経由の **実 OpenStreetMap ラスタタイル**。

[English README](README.md) · [docs](docs/index.md) · [連続ズーム技術解説](docs/continuous-zoom.ja.html)

初期表示: **新札幌駅**付近（約 141.47°E, 43.04°N）、ズーム 14。
ドラッグでパン、ホイールで少数ズーム（整数 z のあいだはタイルが伸びる。キーパッド +/- は ±1）。

## 操作

| 入力 | 効果 |
|---|---|
| 地図上ドラッグ | スムーズパン |
| スクロールホイール | カーソル中心の少数ズーム（約 1/4 段） |
| キーパッド +/- | 中央基準で ±1 |
| 矢印キー | タイル1枚分ずらす |
| Esc | 終了 |

## ビルドと実行

```bash
cd kngn-map-client
direnv exec ../kngn zig build run          # 既定は HTTPS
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

- 連続カメラの **640×512** 地図ビュー（少数ズーム対応）
- FIFO キュー帯とカウンタ（needed / queued / inflight / ready / failed、lon/lat/zoom/demand）
- `(c) OpenStreetMap` 表示

取得は**厳格な直列 FIFO**のままなので、要求順が画面で追いやすい。

## 連続ズーム（要約）

- カメラズームは `f64`。OSM 取得は整数の **demand** z（段の途中は `ceil`）。
- 近い整数 z の ready タイルは残し、stretch blit で下地にする。
- demand z の待ちスピナーは下地を消さずに重ねる。
- 需要外になったキューはネットワークに出る前に落とす。

詳細: [docs/continuous-zoom.ja.html](docs/continuous-zoom.ja.html)。

## ホットパス

フレーム毎: 画面上 ready の stretch blit（≤128 スロット）、demand z スピナー、HUD。
HTTPS と PNG 復号はワーカー。フレームループ内アロケーションなし。
