# sz

高速なディレクトリサイズビジュアライザー。`du` より速く、インタラクティブな TUI モードも備えています。

## 特徴

- **高速スキャン**: 並列ワーカーがディレクトリを走査する（Linux と macOS で同じスキャナ）
- **ツリー表示 / フラット表示**: ディレクトリ構造を見やすく可視化
- **インタラクティブ TUI**: キーボード操作でディレクトリを探索・削除
- **フィルタリング**: サイズ・名前・更新日時・プリセットで絞り込み
- **エクスポート**: JSON / CSV 形式で出力、スナップショット比較
- **Zig 製**: 単一バイナリで依存なし

## Installation

### Homebrew (macOS) — recommended

```sh
brew tap AI1411/sz
brew install sz
```

### Build from source

Requirements: [Zig](https://ziglang.org/) 0.15.x. CI and the release build use 0.15.2. Newer versions are untested.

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
sz [OPTIONS] [PATH ...]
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

# 値の密着、スイッチの結合、- で始まるディレクトリ
sz --depth=2 -Lx -- -dir

# フラット表示 (サイズ降順)
sz --flat /usr/local

# インタラクティブ TUI モード
sz -i /home/user
```

### 容量の増加を CI で検査する

```sh
# main のビルド後に保存して、比較するジョブに引き渡す
sz --save baseline.json dist

# PR のビルド後に同じ条件で比較
sz --compare baseline.json --assert-growth 10MB dist
```

フィルタ後の合計が基準から 10 MB（10 × 1024 × 1024 バイト）を超えて増えたら、増加したディレクトリを増加量順に表示して終了コード 1 を返します。親の増加量には子の増加分も含みます。上限と同じ場合や減少した場合は通常の比較結果を表示します。

### ディレクトリ別の容量上限

`sz --budget budgets.json dist` で、次のような JSON を指定します。

```json
{"js":"5MB", "assets/images":"30MB", ".":"50MB"}
```

キーは走査起点からの相対ディレクトリ名（`.` は全体）、値は上限の文字列です。各対象を独立に計測し、別の対象にもリンクがあるファイルはそれぞれの対象内で一度ずつ数えます。通常はディスク使用量、`--apparent` 指定時は見かけのサイズを使います。フィルタ後の各容量と上限をバイト単位で表示し、上限超過、対象の欠落、走査エラー、設定不備で終了コード 1 を返します。同じ上限値は許容します。設定は 1 MiB までで、他の出力モードと排他です。

### 重複ファイルを探す

`sz --duplicates --min 100MB ~/Downloads` は `--files` と同じ条件で絞り込み、ファイル長が等しい候補だけを読み込んで BLAKE3 で内容を照合します。ハードリンクなど同じ実体の別名は辞書順で最初のパスにまとめます。各グループで先頭の一つを残した場合の残りのディスク使用量（`--apparent` ならファイル長）を表示します。共有ブロックなどにより実際の解放量は異なります。読み取りエラーや照合時に検出した変更は報告し、終了コード 1 を返します。

### 拡張子の内訳

`sz --group-by ext ~/Downloads` は最後の拡張子を ASCII 小文字に揃え、容量、ファイル数、合計に対する割合を容量順に表示します。`.env` や末尾がドットのファイルは `(none)` です。`--files` と同じくファイル単位で絞り込みます。ハードリンクはパスごとに数え、容量は対象内で辞書順が先の拡張子に一度だけ加算します。

### Git プロジェクト別のキャッシュ容量

`sz --group-by project ~/repos` は走査範囲内で `.git` ディレクトリまたはファイルを持つプロジェクトを検出します。`--group-by cache` と同じ種類のキャッシュを最も近いプロジェクトに集計し、容量があるものを絶対パスで表示します。同一プロジェクト内でキャッシュが入れ子になっても一度だけ数えます。ハードリンクの容量は親ディレクトリの絶対パスが辞書順で最初のものに計上します。`.git` 内とプロジェクト外のファイルは集計から除き、`--assert-max` は表示対象の合計に適用します。

### 大きいファイルや開発キャッシュを探す

```sh
sz --files -t 20 ~/Downloads
sz --group-by cache ~/repos
sz ~/Downloads ~/Library/Caches ~/repos
```

3 つの表示では最大の行を 100% とし、容量順に並べます。

- `--files` は全階層を通して上位のファイルを絶対パスで表示します。既定は 10 件で、同サイズならパス順です。ハードリンクは各パスを順位に含め、合計容量には一度だけ加算します。`--min`、`--max`、`--older` は個々のファイルに適用し、`--assert-max` は上位に絞る前の合計で判定します。
- `--group-by cache` は `node_modules`、`.zig-cache`、`zig-cache`、`target`、`__pycache__`、`.next`、`.gradle` を名前別に合計します。入れ子は最も外側の種類に一度だけ計上し、`--assert-max` は全種類の合計で判定します。
- 2〜64 個のパスを指定すると各ディレクトリを独立に集計します。親子関係にある場合も各パスの全体を表示し、`--assert-max` はパスごとに判定します。

## オプション一覧

| オプション | 説明 |
|-----------|------|
| `-d, --depth <N>` | 表示する最大深さ (デフォルト: 3) |
| `-t, --top <N>` | ディレクトリあたりの最大表示件数 (デフォルト: 10) |
| `-j, --jobs <N>` | 並列ワーカー数 (デフォルト: min(CPU コア数, 8)、上限は CPU 数の 4 倍かつ 256) |
| `--duplicates` | 重複するファイルのパスと容量を表示 |
| `--files` | 全階層のファイルをサイズ順に表示 |
| `--group-by project` | Git プロジェクト別のキャッシュ合計 |
| `--group-by ext` | 拡張子別の容量、件数、構成比を表示 |
| `--group-by cache` | 開発キャッシュを種類別に集計 |
| `--budget <JSON>` | 相対ディレクトリ別の容量上限を検査 |
| `--assert-growth <SIZE>` | `--compare` で合計の増加量が上限を超えたら exit 1 |
| `--flat` | フラット表示 (サイズ降順) |
| `-L, --follow-links` | シンボリックリンクを追跡 |
| `-x, --cross-mount` | マウントポイントを跨いでスキャン (デフォルトは跨がない。`du -x` とは逆の意味) |
| `-m, --min <SIZE>` | SIZE 以上のエントリのみ表示 (例: `100MB`) |
| `-M, --max <SIZE>` | SIZE 以下のエントリのみ表示 |
| `--exclude PATTERN` | PATTERN に一致するエントリを除外 (繰り返し指定可、カンマ区切り可) |
| `--only PATTERN` | PATTERN に一致するエントリのみ表示 (繰り返し指定可、カンマ区切り可) |
| `--preset NAME` | プリセットフィルタを適用 (`dev`, `media`, `logs`) |
| `--json` | JSON 形式で stdout に出力 |
| `--csv` | CSV 形式で stdout に出力 |
| `--save <PATH>` | スキャン結果を JSON スナップショットとして保存 |
| `--apparent` | ディスク使用量ではなく見かけ上のサイズ (`st_size`) を使用 |
| `--older <Nd>` | N 日より古いエントリのみ表示 (例: `30d`) |
| `--assert-max <SZ>` | フィルタ後の合計サイズが SIZE を超えたら exit 1 (例: `500MB`) |
| `--compare <PATH>` | 保存済み JSON スナップショットと比較 |
| `-1, --one-level` | 1 階層のみ表示 (`--depth 1` と同等) |
| `-i, --interactive` | インタラクティブ TUI モードを起動 |
| `--color <WHEN>` | 色付け。`auto`（既定）、`always`、`never` |
| `-h, --help` | ヘルプを表示 |
| `-V, --version` | バージョンを表示 |
| `--` | 以降をオプションではなくパスとして扱う |

値を取るオプションは `--depth=2` や `-d2` のように値を付けて書けます。スイッチは `-Lx` のように結合できます。`--` より後ろはパスなので、`-` で始まるディレクトリ名を指定できます。値を 1 つ取るオプションを繰り返すとエラーになります。`--exclude` と `--only` は繰り返せます。

`--exclude` と `--only` はどちらもカンマ区切りです。パターンは `--preset` が追加するものも含めて 32 個までで、超えるとエラーになります。パターン自体にカンマは含められません。

`--compare`、`--save`、`--json`、`--csv`、`-i`、`--flat`、`--duplicates`、`--files`、`--group-by`、複数パスの指定は同時に指定できません。矛盾する組み合わせと、`--assert-max` / `--min` / `--max` の不正なサイズ、存在しない `--compare` のファイルは、走査の前にエラーになります。`--assert-max` はこれらの出力のいずれか一つと併用でき、上限以内ならその出力を行います。

SIZE は整数と単位 `B`、`KB`、`MB`、`GB`、`TB` の組み合わせです。1 KB は 1024 バイトで、単位の大文字と小文字は区別しません。単位を省略するとバイトとして扱います。`1.5GB` のような小数と、`K` や `KiB` のような表記はエラーになります。

`-d` と `-t` はツリー表示に効きます。`--flat` と `--files` は `-t` だけを使います。`--json` と `--csv` はどちらも無視し、全ディレクトリを出力します。

`--color=auto`（既定）は、標準出力が端末で `NO_COLOR` が未設定または空のときだけ、ディレクトリ名・サイズ・バーに色を付けます。パイプやリダイレクトでは色を付けません。`--color=always` は常に色を付け、`--color=never` は消し、空でない `NO_COLOR` は `auto` の色を消します。

## 終了コード

| コード | 意味 |
|--------|------|
| 0 | スキャンが完了した。ヘルプとバージョンの表示も 0 |
| 1 | 使い方の誤り、対象パスにアクセスできない、スキャンが不完全（権限拒否や読み飛ばし）、または `--assert-max` / `--assert-growth` の超過 |

開けないパスは次の形で stderr に出します。

```text
sz: cannot access '/nonexistent': No such file or directory
```

## TUI モード

`sz -i` で起動するインタラクティブモードのキー操作:

| キー | 動作 |
|------|------|
| `↑` / `↓` | カーソル移動 |
| `Enter` | ディレクトリを展開 / 折りたたむ |
| `→` | 選択ディレクトリにドリルダウン |
| `←` | 上位ディレクトリに戻る |
| `r` | 同じ条件で再計測し、選択・展開位置を保って前回との差を表示。新規ディレクトリは全量を増加分とし、削除分は親の差に反映 |
| `s` | ソート順を切り替え (size → name → files → 再計測後は growth（増加量順） → size) |
| `d` | 選択アイテムを削除 (確認ダイアログあり) |
| `q` | 終了 |

ターミナルをリサイズすると自動的に再描画されます (SIGWINCH 対応)。

## フィルタ例

`--exclude` / `--only` / `--min` / `--max` / `--older` / `--preset` で除外したエントリは、合計サイズ・ファイル数・ディレクトリ数・割合バー・`--assert-max` に含まれません。残したディレクトリの直下にあるファイルは合計に残ります。`--only` と `media` / `logs` プリセットは、パターンに一致したファイルだけを数えます。拡張子の大文字と小文字は区別しません。

```sh
# 100MB 以上のディレクトリのみ表示
sz -m 100MB /var

# node_modules を除外
sz --exclude node_modules ~/projects

# 配下のファイルが 30 日以上更新されていないディレクトリを表示
sz --older 30d ~/Downloads

# CI でサイズ上限チェック (超えたら exit 1)
sz --assert-max 500MB ./dist
```

## エクスポートと比較

```sh
# スナップショットを保存
sz --save baseline.json /home/user

# 変更を比較
sz --compare baseline.json /home/user

# JSON で出力
sz --json /var/log | jq '.entries[].name'
```

JSON の構造は次のとおりです。`path` は `PATH` からの相対パス、`size` はバイト数、`percentage` はルートの合計サイズに対する割合です。`children` は `entries` と同じ形で入れ子になります。

```json
{
  "root": "src",
  "total_size": 483328,
  "total_files": 24,
  "total_dirs": 5,
  "scan_time_ms": 0,
  "entries": [
    {
      "name": "render",
      "path": "render",
      "size": 151552,
      "percentage": 31.4,
      "files": 5,
      "dirs": 0,
      "children": []
    }
  ]
}
```

CSV の列は `path,size_bytes,files,dirs,percentage` です。CSV の `path` は `PATH` から始まります (例: `src/render`)。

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

## ベンチマーク

### 計測環境

| 項目 | 値 |
|------|-----|
| CPU | Apple M4 Max (16コア) |
| RAM | 128 GB |
| OS | macOS 26.7 |
| ビルド | `zig build -Doptimize=ReleaseFast` (Zig 0.15.2) |
| 計測ツール | [hyperfine](https://github.com/sharkdp/hyperfine) 1.20.0 (warmup 3回, 20回計測) |
| 指標 | 平均の実時間（wall clock）と CPU 時間（user + system） |
| ワーカー数 | 既定は min(CPU コア数, 8)。この 16 コアでは `-j` なしで 8 スレッド |
| 比較対象 | macOS 標準の `du`、gdu 5.34.4、dust 1.2.4、ncdu 2.9.2 (いずれも Homebrew 版) |

### 10 万ファイル (100,000 files)

1,000 個のディレクトリに 1 KiB のファイルを 100 個ずつ置いたツリーを、ファイルキャッシュが効いた状態でスキャンした結果です。

| ツール | 平均実時間 | CPU 時間 | sz との比 |
|--------|-----------|---------|----------|
| **sz** | **79.0 ± 4.3 ms** | **609 ms** | **1.00x** |
| gdu | 93.2 ± 5.0 ms | 944 ms | 1.18x 遅い |
| sz `-j 16` | 103.8 ± 8.0 ms | 1,323 ms | 1.31x 遅い |
| du | 107.2 ± 1.9 ms | 107 ms | 1.36x 遅い |
| dust | 111.0 ± 6.3 ms | 975 ms | 1.40x 遅い |
| sz `-j 1` | 170.7 ± 6.1 ms | 169 ms | 2.16x 遅い |
| ncdu | 185.9 ± 15.2 ms | 184 ms | 2.35x 遅い |

sz は 8 スレッドで実時間を短縮しますが、CPU 時間は `du` の約 5.7 倍かかります。ワーカーを 1 つにすると `du` より遅くなります。16 スレッドは 8 スレッドより実時間も CPU 時間も長くなります。

Linux でもスキャナは同じですが、Linux では計測していません。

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
  'sz -j 16 bench' \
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
| バイナリサイズ | **397 KB** | OS標準 | 385 KB | 2.3 MB | 19.6 MB |

## プラットフォームサポート

| プラットフォーム | 配布 | 確認 |
|-----------------|------|------|
| macOS Apple Silicon (arm64) | Homebrew と `sz-macos-arm64` | CI（macos-15）でテスト。リリースジョブでビルド |
| macOS Intel (x86_64) | Homebrew と `sz-macos-x86_64` | リリースジョブが macos-15 上でクロスコンパイル |
| Linux x86_64 | なし。ソースから `zig build` | CI（ubuntu-latest）で `zig build test` |
| Linux aarch64 | なし。ソースから `zig build` | リリースと CI の対象外。Ubuntu 24.04 のコンテナで手動確認 |

Homebrew formula は macOS のみ。リリースに載るバイナリも macOS の 2 つだけ。

### バイナリサイズ

| ビルドモード | サイズ (macOS arm64) | サイズ (Linux aarch64) |
|------------|-------------------|----------------------|
| `ReleaseFast` | 397 KB | 3.8 MB (デバッグ情報を含む) |
| `ReleaseSmall` | 261 KB | 197 KB |
| `ReleaseSmall` + strip | 213 KB | - |

macOS のバイナリは libSystem を動的リンクする。それ以外のライブラリはリンクしない。Linux でソースからビルドしたバイナリは静的リンクで、外部の libc には依存しない。Linux 列は配布物ではなく、ソースビルドのサイズ例。

## ライセンス

MIT
