# sz

ディレクトリサイズビジュアライザー。並列スキャンで `du` より短い時間で結果を出し、インタラクティブな TUI モードも備えています。

## 特徴

- **並列スキャン**: 既定で CPU コア数ぶんのワーカーがディレクトリを走査
- **ツリー表示 / フラット表示**: ディレクトリ単位でサイズと割合を可視化 (個々のファイルは表示しません)
- **インタラクティブ TUI**: キーボード操作でディレクトリを探索・削除
- **フィルタリング**: サイズ・ディレクトリ名・更新日時・プリセットで絞り込み
- **エクスポート**: JSON / CSV 形式で出力、スナップショット比較
- **Zig 製**: 単一バイナリで外部ライブラリ不要

## Installation

### Homebrew (macOS) — recommended

```sh
brew tap AI1411/sz
brew install sz
```

### Build from source

Requirements: [Zig](https://ziglang.org/) 0.15.x. The release build uses 0.15.2. Newer versions are untested.

```sh
git clone https://github.com/AI1411/sz.git
cd sz
zig build -Doptimize=ReleaseFast
```

The binary is generated at `zig-out/bin/sz`.

```sh
# Optionally add to PATH
cp zig-out/bin/sz ~/.local/bin/
```

## 使い方

```sh
sz [OPTIONS] [PATH]
```

`PATH` を省略するとカレントディレクトリをスキャンします。

### 基本例

```sh
# カレントディレクトリをスキャン
sz

# 指定ディレクトリをスキャン
sz /home/user

# 深さ2まで表示、上位5件に絞る
sz -d 2 -t 5 /var/log

# フラット表示 (サイズ降順)
sz --flat /usr/local

# インタラクティブ TUI モード
sz -i /home/user
```

## オプション一覧

| オプション | 説明 |
|-----------|------|
| `-d, --depth <N>` | 表示する最大深さ (デフォルト: 3) |
| `-t, --top <N>` | ディレクトリあたりの最大表示件数 (デフォルト: 10) |
| `-j, --jobs <N>` | 並列ワーカー数 (デフォルト: CPU コア数) |
| `--flat` | フラット表示 (サイズ降順) |
| `-L, --follow-links` | シンボリックリンクを追跡 (リンク先がディレクトリの場合、中身は辿りません) |
| `-x, --cross-mount` | マウントポイントを跨いでスキャン (デフォルトは跨がない。`du -x` とは逆の意味) |
| `-m, --min <SIZE>` | SIZE 以上のディレクトリのみ表示 (例: `100MB`) |
| `-M, --max <SIZE>` | SIZE 以下のディレクトリのみ表示 |
| `--exclude PATTERN` | 名前が PATTERN に一致するディレクトリを表示から除外 (繰り返し指定可、カンマ区切り可) |
| `--only PATTERN` | 名前が PATTERN に一致するディレクトリのみ表示 (繰り返し指定可、カンマ区切り可) |
| `--preset NAME` | プリセットフィルタを適用 (`dev`, `media`, `logs`) |
| `--json` | JSON 形式で stdout に出力 |
| `--csv` | CSV 形式で stdout に出力 |
| `--save <PATH>` | スキャン結果を JSON スナップショットとして保存 (画面には何も出力しません) |
| `--apparent` | ディスク使用量ではなく見かけ上のサイズ (`st_size`) を使用 |
| `--older <Nd>` | 更新日時が N 日より古いディレクトリのみ表示 (例: `30d`) |
| `--assert-max <SZ>` | 合計サイズが SIZE を超えたら exit 1 (例: `500MB`) |
| `--compare <PATH>` | 保存済み JSON スナップショットと比較 |
| `-1, --one-level` | 1 階層のみ表示 (`--depth 1` と同等) |
| `-i, --interactive` | インタラクティブ TUI モードを起動 |
| `-h, --help` | ヘルプを表示 |
| `-V, --version` | バージョンを表示 |

オプションの書式と適用範囲は次のとおりです。

- **SIZE**: 整数と単位 `B`, `KB`, `MB`, `GB`, `TB` の組み合わせです。1 KB は 1024 バイトで、単位の大文字小文字は区別しません。単位を省略するとバイトとして扱います。`1.5GB` のような小数と、`K` や `KiB` のような表記は使えません。
- **PATTERN**: ディレクトリ名に対する glob です。`*` は任意の文字列、`?` は任意の 1 文字に一致します。
- **`--preset dev`**: `node_modules`, `.git`, `target`, `dist`, `build` などの開発用ディレクトリを `--exclude` に追加します。
- **`-d` と `-t`**: ツリー表示に効きます。`--flat` は `-t` だけを使います。`--json` と `--csv` はどちらも無視し、全ディレクトリを出力します。
- **出力モード**: `--assert-max`, `--compare`, `--save`, `--json`, `--csv`, `-i` を同時に指定すると、この並び順で最初の 1 つだけが実行されます。

## TUI モード

`sz -i` で起動するインタラクティブモードのキー操作:

| キー | 動作 |
|------|------|
| `↑` / `↓` | カーソル移動 |
| `Enter` | ディレクトリを展開 / 折りたたむ |
| `→` | 選択ディレクトリにドリルダウン |
| `←` | 上位ディレクトリに戻る |
| `s` | ソート順を切り替え (size → name → files → size) |
| `d` | 選択アイテムを削除 (確認ダイアログで `y` を押すと実行) |
| `q` | 終了 |

ターミナルをリサイズすると自動的に再描画されます (SIGWINCH 対応)。

> [!WARNING]
> `Enter` で展開した子ディレクトリを `d` で削除しないでください。親の階層にある同名のディレクトリが代わりに削除されます ([#69](https://github.com/AI1411/sz/issues/69))。削除したいディレクトリには `→` でドリルダウンしてから `d` を押してください。削除はゴミ箱を経由せず、元に戻せません。

## フィルタ例

```sh
# 100MB 以上のディレクトリのみ表示
sz -m 100MB /var

# node_modules を表示から除外
sz --exclude node_modules ~/projects

# 30 日以上更新されていないディレクトリを表示
sz --older 30d ~/Downloads

# CI でサイズ上限チェック (超えたら exit 1)
sz --assert-max 500MB ./dist
```

フィルタは表示するディレクトリを絞り込むだけです。ルートの合計サイズ、ファイル数、`--assert-max` の判定には、除外したディレクトリも含まれます。

## エクスポートと比較

```sh
# スナップショットを保存
sz --save baseline.json /home/user

# 変更を比較
sz --compare baseline.json /home/user

# JSON で出力
sz --json /var/log | jq -r '.entries[].path'
```

`--compare` には、スナップショットを保存したときと同じ `PATH` とオプションを指定してください。別のディレクトリを指定すると、すべての項目が新規として表示されます。

JSON の構造は次のとおりです。`path` はディレクトリ名、`size` はバイト数、`percentage` は親ディレクトリに対する割合です。`children` は `entries` と同じ形で入れ子になります。

```json
{
  "root": "src",
  "total_size": 258048,
  "total_files": 23,
  "total_dirs": 5,
  "scan_time_ms": 0,
  "entries": [
    {
      "path": "scanner",
      "size": 90112,
      "percentage": 34.9,
      "files": 6,
      "dirs": 0,
      "children": []
    }
  ]
}
```

CSV の列は `path,size_bytes,files,dirs,percentage` です。JSON と違い、`path` は `PATH` から始まるパス (例: `src/scanner`)、`percentage` はルートの合計サイズに対する割合です。

## スクリーンショット

### ツリー表示

```
$ sz -d 2 -t 5 ~/projects/myapp

  831.2 MB  myapp
  ├── 829.0 MB  .zig-cache  ▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓  99.7%
  │   ├── 818.8 MB  o  ▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓  98.8%
  │   ├──  9.5 MB  h  ░░░░░░░░░░░░░░░░░░░░  1.1%
  │   └── 784.0 KB  z  ░░░░░░░░░░░░░░░░░░░░  0.1%
  ├──  1.3 MB  .git  ░░░░░░░░░░░░░░░░░░░░  0.2%
  │   ├──  1.1 MB  objects  ▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓░░░  85.8%
  │   └── 44.0 KB  logs  ▓░░░░░░░░░░░░░░░░░░░  3.4%
  ├── 252.0 KB  src  ░░░░░░░░░░░░░░░░░░░░  0.0%
  └── 188.0 KB  (2 others)  ░░░░░░░░░░░░░░░░░░░░  0.0%

  2356 files, 378 dirs, 34ms
```

### フラット表示

```
$ sz --flat -t 5 ~/projects/myapp/src

  88.0 KB  ./scanner/
  68.0 KB  ./render/
  36.0 KB  ./utils/
  28.0 KB  ./export/
  20.0 KB  ./filter/

  Showing top 5 of 5 dirs (--top N to change)
  1ms
```

## 既知の問題

結果の正しさと安全性に関わる問題です。全件は [Issues](https://github.com/AI1411/sz/issues) にあります。

- **TUI の削除**: 展開した子ディレクトリを削除すると、同名の別ディレクトリが削除されます ([#69](https://github.com/AI1411/sz/issues/69))。削除に失敗しても画面上は削除済みと表示されます ([#70](https://github.com/AI1411/sz/issues/70))。
- **フィルタと合計**: フィルタで除外したディレクトリも、合計サイズと `--assert-max` の判定に含まれます ([#74](https://github.com/AI1411/sz/issues/74))。
- **ファイル名でのフィルタ**: パターンはディレクトリ名にだけ適用されます。そのため `--only '*.log'`、`--preset media`、`--preset logs` は何も表示しません ([#75](https://github.com/AI1411/sz/issues/75))。`--older` はディレクトリ自身の更新日時で判定し、配下のファイルの更新日時は見ません ([#79](https://github.com/AI1411/sz/issues/79))。
- **サイズの集計**: ハードリンクされたファイルはリンクの数だけ重複して計上されます ([#76](https://github.com/AI1411/sz/issues/76))。`-L` を指定しても、シンボリックリンク先のディレクトリは 0 B と表示されます ([#77](https://github.com/AI1411/sz/issues/77))。
- **JSON / CSV の出力**: 名前に含まれる `"`、`,`、改行、制御文字をエスケープしません。そのような名前があると、出力が壊れます ([#81](https://github.com/AI1411/sz/issues/81), [#82](https://github.com/AI1411/sz/issues/82))。

## ベンチマーク

### 計測環境

| 項目 | 値 |
|------|-----|
| CPU | Apple M4 Max (16コア) |
| RAM | 128 GB |
| OS | macOS 26.7 |
| ストレージ | 内蔵 SSD |
| ビルド | `zig build -Doptimize=ReleaseFast` (sz 0.1.2, Zig 0.15.2) |
| 計測ツール | [hyperfine](https://github.com/sharkdp/hyperfine) 1.20.0 (warmup 3回, 20回計測) |
| 比較対象 | macOS 標準の `du`、gdu 5.34.4、dust 1.2.4、ncdu 2.9.2 (いずれも Homebrew 版) |

### 10 万ファイル (100,000 files)

1,000 個のディレクトリに 1 KiB のファイルを 100 個ずつ置いたツリーを、ファイルキャッシュが効いた状態でスキャンした結果です。

| ツール | 平均時間 (実時間) | CPU 時間 | sz との比 |
|--------|---------|---------|----------|
| gdu | 90.7 ± 4.2 ms | 871 ms | 0.95x |
| **sz** | **95.9 ± 8.2 ms** | **1,098 ms** | **1.00x** |
| dust | 108.8 ± 2.9 ms | 971 ms | 1.13x 遅い |
| du | 130.2 ± 3.5 ms | 129 ms | 1.36x 遅い |
| sz `-j 1` | 184.1 ± 4.9 ms | 183 ms | 1.92x 遅い |
| ncdu | 185.9 ± 3.2 ms | 185 ms | 1.94x 遅い |

sz と gdu の差は計測のばらつきの範囲内です。sz は 16 ワーカーで実時間を短縮しますが、CPU 時間は `du` の約 8.5 倍かかります。ワーカーを 1 つにすると `du` より遅くなります。

### 再現手順

```sh
# 1,000 ディレクトリ × 100 ファイル (各 1 KiB) を作成
mkdir bench && cd bench
python3 - <<'EOF'
import os
for i in range(1000):
    d = f"d{i // 100:02d}/s{i:04d}"
    os.makedirs(d)
    for j in range(100):
        with open(f"{d}/f{j:03d}.txt", "wb") as f:
            f.write(b"x" * 1024)
EOF
cd ..

# Homebrew 版 gdu のコマンド名は gdu-go
hyperfine -N --warmup 3 --runs 20 \
  'sz bench' \
  'sz -j 1 bench' \
  '/usr/bin/du -sh bench' \
  'gdu-go -n -p -c bench' \
  'dust -P bench' \
  'ncdu -0 -o /dev/null bench'
```

## 他ツールとの比較

macOS 上の Homebrew 版 (ncdu 2.9.2、dust 1.2.4、gdu 5.34.4) と比べた結果です。

| 機能 | sz | du | ncdu | dust | gdu |
|------|:--:|:--:|:----:|:----:|:---:|
| 並列スキャン | ✅ | ❌ | ✅ (`-t` 指定時) | ✅ | ✅ |
| TUI モード | ✅ | ❌ | ✅ | ❌ | ✅ |
| JSON 出力 | ✅ | ❌ | ✅ | ✅ | ✅ |
| CSV 出力 | ✅ | ❌ | ❌ | ❌ | ❌ |
| スナップショット比較 | ✅ | ❌ | ❌ | ❌ | ❌ |
| フィルタリング | ✅ | 限定的 | 限定的 | ✅ | 限定的 |
| 単一バイナリ | ✅ | ✅ | ✅ | ✅ | ✅ |
| 外部ライブラリ不要 | ✅ | ✅ | ❌ (ncurses, zstd) | ✅ | ✅ |
| バイナリサイズ | **321 KB** | OS標準 | 385 KB | 2.3 MB | 19.6 MB |

## プラットフォームサポート

| プラットフォーム | 配布バイナリ | 確認状況 |
|-----------------|:-----------:|---------|
| macOS Apple Silicon (arm64) | ✅ | 動作確認済み |
| macOS Intel (x86_64) | ✅ | クロスコンパイルのみ確認 |
| Linux aarch64 (ARM/Raspberry Pi) | ❌ | Ubuntu 24.04 のコンテナで動作確認済み |
| Linux x86_64 | ❌ | クロスコンパイルのみ確認 |

配布バイナリは [GitHub Releases](https://github.com/AI1411/sz/releases) と Homebrew で入手できます。Linux ではソースからビルドしてください。クロスコンパイルするには `-Dtarget=x86_64-linux` のようにターゲットを指定します。

ディレクトリの走査には、どのプラットフォームでも Zig 標準ライブラリを使います。`io_uring` などの Linux 専用の最適化は入っていません。

### バイナリサイズ

| ビルドモード | サイズ (macOS arm64) | サイズ (Linux aarch64) |
|------------|-------------------|----------------------|
| `ReleaseFast` | 321 KB | 2.4 MB (デバッグ情報を含む) |
| `ReleaseSmall` | 217 KB | 154 KB |
| `ReleaseSmall` + strip | 180 KB | - |

Linux 向けは静的リンクです。macOS 向けは OS 標準の `libSystem` だけを動的リンクします。

## ライセンス

MIT
