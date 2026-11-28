const std = @import("std");
const args_mod = @import("utils/args.zig");
const scanner = @import("scanner/parallel.zig");
const tree = @import("render/tree.zig");
const flat = @import("render/flat.zig");
const compare_render = @import("render/compare.zig");
const tui = @import("render/tui.zig");
const size_fmt = @import("size_fmt");
const types = @import("types");
const pattern_filter = @import("filter/pattern.zig");
const size_filter = @import("filter/size.zig");
const age_filter = @import("filter/age.zig");
const preset_mod = @import("filter/preset.zig");
const json_export = @import("json_export");
const csv_export = @import("csv_export");
const snapshot = @import("snapshot");

const version_str = "0.1.2";

const help_text =
    \\sz - directory size visualizer
    \\
    \\USAGE:
    \\  sz [OPTIONS] [PATH]
    \\
    \\ARGS:
    \\  PATH  Directory to scan (default: current directory)
    \\
    \\OPTIONS:
    \\  -d, --depth <N>        Max display depth (default: 3)
    \\  -t, --top <N>          Max entries per directory (default: 10)
    \\  -j, --jobs <N>         Parallel worker count (default: CPU cores)
    \\      --flat             Flat display sorted by size
    \\  -L, --follow-links     Follow symbolic links
    \\  -x, --cross-mount      Cross mount point boundaries
    \\  -m, --min <SIZE>       Show only entries >= SIZE (e.g. 100MB)
    \\  -M, --max <SIZE>       Show only entries <= SIZE
    \\      --exclude PATTERN  Exclude entries matching PATTERN (repeatable)
    \\      --only PATTERN     Show only entries matching PATTERN (repeatable, comma-separated)
    \\      --preset NAME      Apply preset filter (dev, media, logs)
    \\      --json             Output result as JSON
    \\      --csv              Output result as CSV
    \\      --save <PATH>      Save scan result as JSON snapshot
    \\      --apparent         Use apparent size (st_size) instead of disk usage
    \\      --older <Nd>       Show only entries older than N days (e.g. 30d)
    \\      --assert-max <SZ>  Exit 1 if the filtered total exceeds SIZE (e.g. 500MB)
    \\      --compare <PATH>   Compare with saved JSON snapshot
    \\  -1, --one-level        Show only one level deep (equiv. to --depth 1)
    \\  -i, --interactive      Launch interactive TUI mode
    \\  -h, --help             Show this help message
    \\  -V, --version          Show version
    \\
    \\FILTERS:
    \\  Entries removed by --exclude, --only, --min, --max, --older, or --preset
    \\  are left out of totals, file and directory counts, percentage bars, and
    \\  --assert-max. Files that sit directly inside a kept directory still count.
    \\
;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parsed = args_mod.parse(allocator) catch |err| {
        switch (err) {
            error.InvalidArgument => std.process.exit(1),
            else => return err,
        }
    };

    if (parsed.help) {
        try std.fs.File.stdout().writeAll(help_text);
        return;
    }

    if (parsed.version) {
        try std.fs.File.stdout().writeAll("sz " ++ version_str ++ "\n");
        return;
    }

    // -1 / --one-level: depth を 1 に強制
    if (parsed.one_level) {
        parsed.depth = 1;
    }

    // --preset をパターンバッファに展開する
    if (parsed.preset) |p| {
        switch (p) {
            .dev => {
                for (preset_mod.dev_exclude) |pat| {
                    if (parsed.exclude_count < args_mod.MAX_PATTERNS) {
                        parsed.exclude_buf[parsed.exclude_count] = pat;
                        parsed.exclude_count += 1;
                    }
                }
            },
            .media => {
                for (preset_mod.media_only) |pat| {
                    if (parsed.only_count < args_mod.MAX_PATTERNS) {
                        parsed.only_buf[parsed.only_count] = pat;
                        parsed.only_count += 1;
                    }
                }
            },
            .logs => {
                for (preset_mod.logs_only) |pat| {
                    if (parsed.only_count < args_mod.MAX_PATTERNS) {
                        parsed.only_buf[parsed.only_count] = pat;
                        parsed.only_count += 1;
                    }
                }
            },
        }
    }

    // --min / --max をパース
    const min_size: ?u64 = if (parsed.min_size_str) |s| size_fmt.parse(s) catch blk: {
        std.debug.print("error: invalid size value '{s}'\n", .{s});
        std.process.exit(1);
        break :blk null;
    } else null;

    const max_size: ?u64 = if (parsed.max_size_str) |s| size_fmt.parse(s) catch blk: {
        std.debug.print("error: invalid size value '{s}'\n", .{s});
        std.process.exit(1);
        break :blk null;
    } else null;

    // --older の日数をパース
    const older_days: ?u32 = if (parsed.older_str) |s| age_filter.parseDays(s) catch blk: {
        std.debug.print("error: invalid older value '{s}' (expected e.g. 30d)\n", .{s});
        std.process.exit(1);
        break :blk null;
    } else null;

    const start_ms = std.time.milliTimestamp();
    const result = try scanner.scan(allocator, parsed.path, .{
        .follow_symlinks = parsed.follow_links,
        .cross_mount = parsed.cross_mount,
        .jobs = parsed.jobs,
        .apparent = parsed.apparent,
    });
    const elapsed_ms = std.time.milliTimestamp() - start_ms;

    // 権限エラーサマリーを stderr に出力
    if (result.perm_errors > 0) {
        std.debug.print(
            "sz: {d} {s} could not be accessed (permission denied)\n",
            .{
                result.perm_errors,
                if (result.perm_errors == 1) "directory" else "directories",
            },
        );
    }

    // 現在時刻 (--older フィルタ用)
    const now_sec: i64 = @divTrunc(std.time.milliTimestamp(), 1000);

    // フィルタリングされた DirEntry ツリーを構築する。
    // TUI の削除成功時に、この木のサイズと件数を書き換える。
    var filtered_root = try filterTree(
        allocator,
        &result.root,
        parsed.excludePatterns(),
        parsed.onlyPatterns(),
        min_size,
        max_size,
        older_days,
        now_sec,
    );

    // --assert-max: フィルタ後の合計が閾値を超えた場合は exit 1
    if (parsed.assert_max_str) |ams| {
        const assert_max = size_fmt.parse(ams) catch {
            std.debug.print("error: invalid size value '{s}'\n", .{ams});
            std.process.exit(1);
        };
        if (filtered_root.total_size > assert_max) {
            var actual_buf: [16]u8 = undefined;
            var limit_buf: [16]u8 = undefined;
            std.debug.print("error: size {s} exceeds limit {s}\n", .{
                size_fmt.fmt(&actual_buf, filtered_root.total_size),
                size_fmt.fmt(&limit_buf, assert_max),
            });
            std.process.exit(1);
        }
        return;
    }

    // --compare: スナップショットと比較表示
    if (parsed.compare_path) |cp| {
        const snap = snapshot.load(allocator, cp) catch |err| {
            std.debug.print("error: failed to load snapshot '{s}': {s}\n", .{ cp, @errorName(err) });
            std.process.exit(1);
        };
        var out: std.ArrayList(u8) = .{};
        defer out.deinit(allocator);
        try compare_render.render(out.writer(allocator), allocator, &filtered_root, &snap);
        try std.fs.File.stdout().writeAll(out.items);
        return;
    }

    // --save: JSON スナップショットをファイルに保存
    if (parsed.save_path) |sp| {
        try snapshot.save(allocator, &filtered_root, parsed.path, elapsed_ms, sp);
        return;
    }

    // --json: JSON 形式で stdout へ出力
    if (parsed.json) {
        var out: std.ArrayList(u8) = .{};
        defer out.deinit(allocator);
        try json_export.render(out.writer(allocator), allocator, &filtered_root, .{
            .root_path = parsed.path,
            .scan_time_ms = elapsed_ms,
        });
        try std.fs.File.stdout().writeAll(out.items);
        return;
    }

    // --csv: CSV 形式で stdout へ出力
    if (parsed.csv) {
        var out: std.ArrayList(u8) = .{};
        defer out.deinit(allocator);
        try csv_export.render(out.writer(allocator), &filtered_root, .{
            .root_path = parsed.path,
        });
        try std.fs.File.stdout().writeAll(out.items);
        return;
    }

    // -i / --interactive: TUIモード
    if (parsed.interactive) {
        try tui.run(allocator, &filtered_root, parsed.path);
        return;
    }

    var out: std.ArrayList(u8) = .{};
    defer out.deinit(allocator);

    if (parsed.flat) {
        try flat.render(out.writer(allocator), allocator, &filtered_root, .{
            .top = parsed.top,
        }, elapsed_ms);
    } else {
        try tree.render(out.writer(allocator), &filtered_root, .{
            .depth = parsed.depth,
            .top = parsed.top,
            .color = true,
            .bar_width = 20,
        }, elapsed_ms);
    }

    try std.fs.File.stdout().writeAll(out.items);
}

fn sizeDescending(_: void, a: types.DirEntry, b: types.DirEntry) bool {
    return a.total_size > b.total_size;
}

fn subOrZero(comptime T: type, a: T, b: T) T {
    return if (a >= b) a - b else 0;
}

fn aggregatesDiffer(a: types.DirEntry, b: types.DirEntry) bool {
    return a.total_size != b.total_size or
        a.file_count != b.file_count or
        a.dir_count != b.dir_count or
        a.children.len != b.children.len;
}

const DirectContribution = struct {
    size: u64,
    files: u32,
    dirs: u32,
};

/// 子ディレクトリを除いた、このノード直下の分。
/// スキャン結果は total = 直下ファイル + 子の total、
/// dirs = 直下の子ディレクトリ数 + 子の dirs、という形で保持している。
fn directContribution(entry: *const types.DirEntry) DirectContribution {
    var child_size: u64 = 0;
    var child_files: u32 = 0;
    var child_dirs: u32 = 0;
    for (entry.children) |child| {
        child_size += child.total_size;
        child_files += child.file_count;
        child_dirs += child.dir_count;
    }
    return .{
        .size = subOrZero(u64, entry.total_size, child_size),
        .files = subOrZero(u32, entry.file_count, child_files),
        .dirs = subOrZero(u32, entry.dir_count, child_dirs),
    };
}

/// DirEntry ツリーを再帰的にフィルタリングして新しいツリーを返す。
/// 除外したエントリは合計サイズ・ファイル数・ディレクトリ数に含めない。
/// ディレクトリ直下のファイルは残す。--assert-max と割合バーはこの再集計値を使う。
fn filterTree(
    allocator: std.mem.Allocator,
    entry: *const types.DirEntry,
    exclude_patterns: []const []const u8,
    only_patterns: []const []const u8,
    min_size: ?u64,
    max_size: ?u64,
    older_days: ?u32,
    now_sec: i64,
) !types.DirEntry {
    var filtered: std.ArrayList(types.DirEntry) = .{};
    var order_changed = false;
    for (entry.children) |*child| {
        const name = child.nameSlice();

        // --exclude: マッチしたら除外
        if (exclude_patterns.len > 0 and pattern_filter.matchAny(exclude_patterns, name)) {
            order_changed = true;
            continue;
        }
        // --only: マッチしなければ除外
        if (only_patterns.len > 0 and !pattern_filter.matchAny(only_patterns, name)) {
            // only フィルタは子ノードをスキップするが、孫以降は個別評価のため再帰は続ける
            const sub = try filterTree(allocator, child, exclude_patterns, only_patterns, min_size, max_size, older_days, now_sec);
            if (sub.children.len == 0) {
                order_changed = true;
                continue;
            }
            if (aggregatesDiffer(sub, child.*)) order_changed = true;
            try filtered.append(allocator, sub);
            continue;
        }
        // --min / --max: サイズフィルタ（除外前の合計で判定する）
        if (!size_filter.matchSize(child.total_size, min_size, max_size)) {
            order_changed = true;
            continue;
        }
        // --older: 日付フィルタ
        if (!age_filter.matchOlder(child.mtime, now_sec, older_days)) {
            order_changed = true;
            continue;
        }

        const sub = try filterTree(allocator, child, exclude_patterns, only_patterns, min_size, max_size, older_days, now_sec);
        if (aggregatesDiffer(sub, child.*)) order_changed = true;
        try filtered.append(allocator, sub);
    }

    // 子孫のサイズが変わったときだけ並べ直す。フィルタなしでは元の順序を保つ。
    if (order_changed) {
        std.sort.block(types.DirEntry, filtered.items, {}, sizeDescending);
    }

    const direct = directContribution(entry);
    const removed_dirs = subOrZero(u32, @intCast(entry.children.len), @intCast(filtered.items.len));
    var total_size = direct.size;
    var file_count = direct.files;
    var dir_count = subOrZero(u32, direct.dirs, removed_dirs);
    for (filtered.items) |child| {
        total_size += child.total_size;
        file_count += child.file_count;
        dir_count += child.dir_count;
    }

    return types.DirEntry{
        .name = entry.name,
        .name_len = entry.name_len,
        .total_size = total_size,
        .file_count = file_count,
        .dir_count = dir_count,
        .children = try filtered.toOwnedSlice(allocator),
        .depth = entry.depth,
        .mtime = entry.mtime,
    };
}

test "main compiles" {
    // placeholder test to satisfy `zig build test`
}

fn fixtureEntry(
    name: []const u8,
    total_size: u64,
    file_count: u32,
    dir_count: u32,
    children: []types.DirEntry,
) types.DirEntry {
    return .{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = total_size,
        .file_count = file_count,
        .dir_count = dir_count,
        .children = children,
        .depth = 0,
    };
}

fn filterAlloc(allocator: std.mem.Allocator, entry: *const types.DirEntry, exclude: []const []const u8, min_size: ?u64, max_size: ?u64, older_days: ?u32, now_sec: i64) !types.DirEntry {
    return filterTree(allocator, entry, exclude, &.{}, min_size, max_size, older_days, now_sec);
}

// 除外した子は合計・件数から落ち、直下ファイルは残る。
// --assert-max はこの再集計後の total_size と比較する。
test "filterTree: excluded entries leave totals used by --assert-max" {
    const big_size: u64 = 20 * 1024 * 1024;
    const src_size: u64 = 100 * 1024;
    const direct_size: u64 = 512;

    const pkg = fixtureEntry("pkg", big_size, 1, 0, &.{});
    var nm_children = [_]types.DirEntry{pkg};
    const node_modules = fixtureEntry("node_modules", big_size, 1, 1, &nm_children);
    const src = fixtureEntry("src", src_size, 1, 0, &.{});
    var root_children = [_]types.DirEntry{ node_modules, src };
    var root = fixtureEntry(
        "t",
        big_size + src_size + direct_size,
        3,
        3,
        &root_children,
    );

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{"node_modules"}, null, null, null, 0);

    const kept = src_size + direct_size;
    try std.testing.expectEqual(kept, filtered.total_size);
    try std.testing.expectEqual(@as(u32, 2), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), filtered.children.len);
    try std.testing.expectEqualStrings("src", filtered.children[0].nameSlice());
    try std.testing.expectEqual(src_size, filtered.children[0].total_size);
    try std.testing.expect(filtered.total_size <= 10 * 1024 * 1024);
}

test "filterTree: nested exclude updates ancestors and sibling order" {
    const huge = fixtureEntry("huge", 1_000_000, 1, 0, &.{});
    var big_children = [_]types.DirEntry{huge};
    const big = fixtureEntry("big", 1_000_000, 1, 1, &big_children);
    const small = fixtureEntry("small", 1_000, 1, 0, &.{});
    var root_children = [_]types.DirEntry{ big, small };
    var root = fixtureEntry("root", 1_001_000, 2, 3, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{"huge"}, null, null, null, 0);

    try std.testing.expectEqual(@as(u64, 1_000), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 1), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 2), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 2), filtered.children.len);
    try std.testing.expectEqualStrings("small", filtered.children[0].nameSlice());
    try std.testing.expectEqual(@as(u64, 1_000), filtered.children[0].total_size);
    try std.testing.expectEqualStrings("big", filtered.children[1].nameSlice());
    try std.testing.expectEqual(@as(u64, 0), filtered.children[1].total_size);
    try std.testing.expectEqual(@as(u32, 0), filtered.children[1].file_count);
    try std.testing.expectEqual(@as(u32, 0), filtered.children[1].dir_count);
}

test "filterTree: min and max drop children from parent totals" {
    const big = fixtureEntry("big", 2_000_000, 2, 0, &.{});
    const small = fixtureEntry("small", 100, 1, 0, &.{});
    var root_children = [_]types.DirEntry{ big, small };
    var root = fixtureEntry("root", 2_000_100, 3, 2, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const alloc = arena_inst.allocator();

    const min_filtered = try filterAlloc(alloc, &root, &.{}, 1_000_000, null, null, 0);
    try std.testing.expectEqual(@as(u64, 2_000_000), min_filtered.total_size);
    try std.testing.expectEqual(@as(u32, 2), min_filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), min_filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), min_filtered.children.len);
    try std.testing.expectEqualStrings("big", min_filtered.children[0].nameSlice());

    const max_filtered = try filterAlloc(alloc, &root, &.{}, null, 1_000, null, 0);
    try std.testing.expectEqual(@as(u64, 100), max_filtered.total_size);
    try std.testing.expectEqual(@as(u32, 1), max_filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), max_filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), max_filtered.children.len);
    try std.testing.expectEqualStrings("small", max_filtered.children[0].nameSlice());
}

test "filterTree: older drops recent children from parent totals" {
    const now: i64 = 1_700_000_000;
    var old = fixtureEntry("old", 400, 1, 0, &.{});
    old.mtime = now - 40 * 86400;
    var recent = fixtureEntry("recent", 9_000, 4, 0, &.{});
    recent.mtime = now - 86400;
    var root_children = [_]types.DirEntry{ old, recent };
    var root = fixtureEntry("root", 9_400, 5, 2, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{}, null, null, 30, now);

    try std.testing.expectEqual(@as(u64, 400), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 1), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), filtered.children.len);
    try std.testing.expectEqualStrings("old", filtered.children[0].nameSlice());
}

test "filterTree: no filters keep aggregates and child order" {
    const a = fixtureEntry("a", 10, 1, 0, &.{});
    const b = fixtureEntry("b", 10, 1, 0, &.{});
    var root_children = [_]types.DirEntry{ a, b };
    var root = fixtureEntry("root", 25, 4, 2, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{}, null, null, null, 0);

    try std.testing.expectEqual(@as(u64, 25), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 4), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 2), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 2), filtered.children.len);
    try std.testing.expectEqualStrings("a", filtered.children[0].nameSlice());
    try std.testing.expectEqualStrings("b", filtered.children[1].nameSlice());
}
