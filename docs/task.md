# sz — 実装状況

`docs/requirements.md` から起こしたチェックリストは、全項目が未チェックのまま残っていた。完了した機能も未着手に見え、削除済みの `src/scanner/posix.zig`、`src/scanner/linux.zig`、`tests/scanner_test.zig` を参照していた。フェーズごとの作業一覧は要件定義書に残し、ここには今のツリーとの対応だけを書く。

## 入っているもの

| 領域 | 場所 |
|------|------|
| 並列スキャナ（Linux と macOS で同じ実装） | `src/scanner/parallel.zig`, `queue.zig`, `worker.zig`, `types.zig` |
| フィルタ | `src/filter/pattern.zig`, `size.zig`, `preset.zig`, `age.zig`, `tree.zig` |
| 表示（ツリー、フラット、バー、比較、TUI） | `src/render/` |
| JSON / CSV / スナップショット | `src/export/` |
| CLI | `src/main.zig`, `src/utils/args.zig` |
| テスト | 各 `.zig` の `test` と `tests/` |

## 入っていないもの

- Linux 専用の `getdents64` スキャナと `io_uring`
- `tests/scanner_test.zig`（スキャナのテストは `src/scanner/parallel.zig` にある）
- デモ GIF
- Linux 向けのリリース成果物と Homebrew formula。配布は macOS のみで、Linux x86_64 は CI でソースをテストする

## ベンチマーク

README の比較表は、既定ワーカー数が CPU コア数だった時期の実時間である。CPU 時間は記録していない。現在の既定は min(CPU コア数, 8) で、表は取り直していない。
