const std = @import("std");
const args_mod = @import("utils/args.zig");
const scanner = @import("scanner/parallel.zig");
const tree = @import("render/tree.zig");
const flat = @import("render/flat.zig");
const compare_render = @import("render/compare.zig");
const tui = @import("render/tui.zig");
const size_fmt = @import("size_fmt");
const types = @import("types");
const pattern_filter = @import("pattern");
const size_filter = @import("filter/size.zig");
const age_filter = @import("filter/age.zig");
const preset_mod = @import("filter/preset.zig");
const json_export = @import("json_export");
const csv_export = @import("csv_export");
const snapshot = @import("snapshot");
const term_safe = @import("term_safe");
const error_text = @import("error_text");
const ansi = @import("ansi");

/// TUI が raw モードのまま落ちると端末が壊れる。先に戻してから通常の panic 表示へ進む。
pub const panic = std.debug.FullPanic(panicRestoreTerminal);

fn panicRestoreTerminal(msg: []const u8, first_trace_addr: ?usize) noreturn {
    tui.restoreTerminal();
    std.debug.defaultPanic(msg, first_trace_addr);
}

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
    \\  -j, --jobs <N>         Parallel worker count (default: min(CPU, 8), max 4x CPU or 256)
    \\      --flat             Flat display sorted by size
    \\  -L, --follow-links     Follow symbolic links
    \\  -x, --cross-mount      Cross mount point boundaries
    \\  -m, --min <SIZE>       Show only entries >= SIZE (e.g. 100MB)
    \\  -M, --max <SIZE>       Show only entries <= SIZE
    \\      --exclude PATTERN  Exclude entries matching PATTERN (repeatable, comma-separated)
    \\      --only PATTERN     Show only entries matching PATTERN (repeatable, comma-separated)
    \\      --preset NAME      Apply preset filter (dev, media, logs)
    \\      --json             Output result as JSON
    \\      --csv              Output result as CSV
    \\      --save <PATH>      Save scan result as JSON snapshot
    \\      --apparent         Use apparent size (st_size) instead of disk usage
    \\      --older <Nd>       Show entries whose newest file is older than N days (e.g. 30d)
    \\      --assert-max <SZ>  Exit 1 if the filtered total exceeds SIZE (e.g. 500MB)
    \\      --compare <PATH>   Compare with saved JSON snapshot
    \\  -1, --one-level        Show only one level deep (equiv. to --depth 1)
    \\  -i, --interactive      Launch interactive TUI mode
    \\      --color <WHEN>     Color output: auto, always, or never (default: auto)
    \\  -h, --help             Show this help message
    \\  -V, --version          Show version
    \\      --                 End options; the next argument is PATH
    \\
    \\  --name=value and attached short values (-d2) are accepted. Short flags
    \\  combine (-Lx). A lone -- ends options, so PATH may start with '-'.
    \\  --exclude and --only are repeatable and comma-separated. At most 32
    \\  patterns are accepted, including ones added by --preset. A pattern
    \\  cannot contain a comma. An option that takes one value cannot be repeated.
    \\
    \\  --compare, --save, --json, --csv, -i, and --flat cannot be combined.
    \\  --assert-max may be combined with one of those outputs.
    \\  --color=auto colors directory names, sizes, and bars when stdout is a
    \\  terminal and NO_COLOR is unset or empty. --color=always forces color.
    \\  --color=never turns it off. Piped output stays plain unless always is set.
    \\
    \\FILTERS:
    \\  Entries removed by --exclude, --only, --min, --max, --older, or --preset
    \\  are left out of totals, file and directory counts, percentage bars, and
    \\  --assert-max. Files directly inside a kept directory still count.
    \\  Directories matching --exclude are not scanned, so their contents stay
    \\  out of those totals and out of the newest-file time used by --older.
    \\  --only and the media/logs presets count only matching files. Extensions
    \\  match without regard to ASCII case.
    \\
    \\EXIT STATUS:
    \\  0  The scan finished, or help or version was printed
    \\  1  Usage was invalid, a path could not be accessed, the scan was incomplete,
    \\     or --assert-max was exceeded
    \\
;

fn applyPreset(parsed: *args_mod.Args) !void {
    const preset = parsed.preset orelse return;
    switch (preset) {
        .dev => {
            for (preset_mod.dev_exclude) |pat| {
                try args_mod.pushPattern("--exclude", &parsed.exclude_buf, &parsed.exclude_count, pat);
            }
        },
        .media => {
            for (preset_mod.media_only) |pat| {
                try args_mod.pushPattern("--only", &parsed.only_buf, &parsed.only_count, pat);
            }
        },
        .logs => {
            for (preset_mod.logs_only) |pat| {
                try args_mod.pushPattern("--only", &parsed.only_buf, &parsed.only_count, pat);
            }
        },
    }
}

pub fn main() void {
    run() catch |err| {
        reportDescribed(err);
        std.process.exit(1);
    };
}

fn run() !void {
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

    // --preset をパターンバッファに展開する。上限を超えたら走査前に止める。
    applyPreset(&parsed) catch |err| switch (err) {
        error.InvalidArgument => std.process.exit(1),
    };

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

    // TUI は端末が無いと raw モードに入れない。走査してから tcgetattr が落ちると
    // `error: Unexpected` になるので、スキャンの前に断る。
    if (launchesTui(&parsed) and !tui.terminalAvailable()) {
        std.debug.print("{s}", .{tui.interactive_requires_terminal_message});
        std.process.exit(1);
    }

    // --compare のファイルは走査が終わってからではなく、ここで開けることを確認する。
    if (parsed.compare_path) |cp| {
        args_mod.ensureCompareFile(cp) catch |err| {
            reportLabeled("sz: failed to load snapshot '", cp, err);
            std.process.exit(1);
        };
    }

    const start_ms = std.time.milliTimestamp();
    // --exclude と --preset dev は走査前に渡す。一致したディレクトリは開かない。
    const result = scanner.scan(allocator, parsed.path, .{
        .follow_symlinks = parsed.follow_links,
        .cross_mount = parsed.cross_mount,
        .jobs = parsed.jobs,
        .apparent = parsed.apparent,
        .only_patterns = parsed.onlyPatterns(),
        .exclude_patterns = parsed.excludePatterns(),
    }) catch |err| switch (err) {
        // スレッド起動失敗は scan 側が理由付きで出している。
        error.WorkerStartFailed => std.process.exit(1),
        else => {
            if (error_text.isPathError(err)) {
                reportCannotAccess(parsed.path, err);
                std.process.exit(1);
            }
            return err;
        },
    };
    const elapsed_ms = std.time.milliTimestamp() - start_ms;

    // 権限エラーと、それ以外で読み取れなかったパスのサマリーを stderr に出す。
    if (result.perm_errors > 0) {
        std.debug.print(
            "sz: {d} {s} could not be accessed (permission denied)\n",
            .{
                result.perm_errors,
                if (result.perm_errors == 1) "directory" else "directories",
            },
        );
    }
    if (result.skip_errors > 0) {
        std.debug.print(
            "sz: {d} {s} skipped due to errors\n",
            .{
                result.skip_errors,
                if (result.skip_errors == 1) "path" else "paths",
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
        // 上限だけの指定は、成功してもツリーを出さない。
        // 他の出力が一緒にあるときは、上限以内ならその出力へ進む。
        if (!hasOutputBesidesAssert(&parsed)) {
            exitIfScanIncomplete(result);
            return;
        }
    }

    // --compare: スナップショットと比較表示
    if (parsed.compare_path) |cp| {
        const snap = snapshot.load(allocator, cp) catch |err| {
            reportLabeled("sz: failed to load snapshot '", cp, err);
            std.process.exit(1);
        };
        const abs_path = resolveAbsolute(allocator, parsed.path);
        var warnings: std.ArrayList(u8) = .{};
        defer warnings.deinit(allocator);
        try snapshot.writeAssumptionWarnings(
            warnings.writer(allocator),
            &snap,
            parsed.path,
            abs_path,
            currentScanOptions(&parsed),
        );
        if (warnings.items.len > 0) {
            std.debug.print("{s}", .{warnings.items});
        }

        var stdout_buffer: [8192]u8 = undefined;
        var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
        try compare_render.render(&stdout_writer.interface, allocator, &filtered_root, &snap);
        try stdout_writer.interface.flush();
        exitIfScanIncomplete(result);
        return;
    }

    // --save: JSON スナップショットをファイルに保存
    if (parsed.save_path) |sp| {
        try snapshot.save(allocator, &filtered_root, parsed.path, elapsed_ms, sp, .{
            .version = snapshot.schema_version,
            .absolute_path = resolveAbsolute(allocator, parsed.path),
            .created_at_ms = std.time.milliTimestamp(),
            .options = currentScanOptions(&parsed),
        });
        exitIfScanIncomplete(result);
        return;
    }

    // --json: JSON 形式で stdout へ出力
    if (parsed.json) {
        var stdout_buffer: [8192]u8 = undefined;
        var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
        try json_export.render(&stdout_writer.interface, allocator, &filtered_root, .{
            .root_path = parsed.path,
            .scan_time_ms = elapsed_ms,
        });
        try stdout_writer.interface.flush();
        exitIfScanIncomplete(result);
        return;
    }

    // --csv: CSV 形式で stdout へ出力
    if (parsed.csv) {
        var stdout_buffer: [8192]u8 = undefined;
        var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
        try csv_export.render(&stdout_writer.interface, allocator, &filtered_root, .{
            .root_path = parsed.path,
        });
        try stdout_writer.interface.flush();
        exitIfScanIncomplete(result);
        return;
    }

    // -i / --interactive: TUIモード
    if (parsed.interactive) {
        tui.run(allocator, &filtered_root, parsed.path) catch |err| switch (err) {
            error.NotATerminal => {
                std.debug.print("{s}", .{tui.interactive_requires_terminal_message});
                std.process.exit(1);
            },
            else => return err,
        };
        exitIfScanIncomplete(result);
        return;
    }

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const use_color = ansi.colorEnabled(parsed.color);
    if (parsed.flat) {
        try flat.render(&stdout_writer.interface, allocator, &filtered_root, .{
            .top = parsed.top,
            .color = use_color,
        }, elapsed_ms);
    } else {
        try tree.render(&stdout_writer.interface, &filtered_root, .{
            .depth = parsed.depth,
            .top = parsed.top,
            .color = use_color,
            .bar_width = 20,
        }, elapsed_ms);
    }
    try stdout_writer.interface.flush();
    exitIfScanIncomplete(result);
}

fn scanIsIncomplete(result: types.ScanResult) bool {
    return result.perm_errors > 0 or result.skip_errors > 0;
}

/// `-i` は他の出力と同時に指定できない。併用できる `--assert-max` があっても TUI は起動する。
fn launchesTui(parsed: *const args_mod.Args) bool {
    return parsed.interactive;
}

fn hasOutputBesidesAssert(parsed: *const args_mod.Args) bool {
    return parsed.compare_path != null or
        parsed.save_path != null or
        parsed.json or
        parsed.csv or
        parsed.interactive or
        parsed.flat;
}

fn exitIfScanIncomplete(result: types.ScanResult) void {
    if (scanIsIncomplete(result)) std.process.exit(1);
}

fn writeStderr(msg: []const u8) void {
    std.fs.File.stderr().writeAll(msg) catch {};
}

fn reportDescribed(err: anyerror) void {
    var buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "sz: {s}\n", .{error_text.describe(err)}) catch "sz: Unexpected error\n";
    writeStderr(msg);
}

fn reportCannotAccess(path: []const u8, err: anyerror) void {
    reportLabeled("sz: cannot access '", path, err);
}

fn reportLabeled(prefix: []const u8, path: []const u8, err: anyerror) void {
    var buf: [std.fs.max_path_bytes + 160]u8 = undefined;
    const msg = formatLabeled(&buf, prefix, path, err) catch blk: {
        break :blk std.fmt.bufPrint(&buf, "{s}path': {s}\n", .{ prefix, error_text.describe(err) }) catch "sz: Unexpected error\n";
    };
    writeStderr(msg);
}

fn formatLabeled(buf: []u8, prefix: []const u8, path: []const u8, err: anyerror) ![]u8 {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();
    try w.writeAll(prefix);
    try term_safe.write(w, path);
    try w.writeAll("': ");
    try w.writeAll(error_text.describe(err));
    try w.writeByte('\n');
    return stream.getWritten();
}

fn resolveAbsolute(allocator: std.mem.Allocator, path: []const u8) []const u8 {
    return std.fs.cwd().realpathAlloc(allocator, path) catch path;
}

fn currentScanOptions(parsed: *const args_mod.Args) json_export.ScanOptions {
    return .{
        .apparent = parsed.apparent,
        .follow_links = parsed.follow_links,
        .cross_mount = parsed.cross_mount,
        .min_size = parsed.min_size_str,
        .max_size = parsed.max_size_str,
        .older = parsed.older_str,
        .exclude = parsed.excludePatterns(),
        .only = parsed.onlyPatterns(),
    };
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

fn displayFiltersOff(
    exclude_patterns: []const []const u8,
    only_patterns: []const []const u8,
    min_size: ?u64,
    max_size: ?u64,
    older_days: ?u32,
) bool {
    return exclude_patterns.len == 0 and
        only_patterns.len == 0 and
        min_size == null and
        max_size == null and
        older_days == null;
}

/// DirEntry ツリーを再帰的にフィルタリングして新しいツリーを返す。
/// 除外したエントリは合計サイズ・ファイル数・ディレクトリ数に含めない。
/// --exclude に一致するディレクトリはスキャン時に辿らない。ここでの除外は、
/// スキャン前の木と、開いたあとで残ったエントリ向けの再集計。
/// --exclude / --min / --max / --older では、残したディレクトリ直下のファイルは残す。
/// --only のファイルはスキャン時に絞り込んである。--assert-max と割合バーはこの再集計値を使う。
/// 表示フィルタが無いときは木を複製しない。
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
    if (displayFiltersOff(exclude_patterns, only_patterns, min_size, max_size, older_days)) {
        return entry.*;
    }

    var filtered: std.ArrayList(types.DirEntry) = .{};
    var order_changed = false;
    for (entry.children) |*child| {
        const name = child.nameSlice();

        // --exclude: マッチしたら除外
        if (exclude_patterns.len > 0 and pattern_filter.matchAny(exclude_patterns, name)) {
            order_changed = true;
            continue;
        }
        // --only: ディレクトリ名が一致しなければ、一致ファイルを持つ子孫だけ残す。
        // ファイルはツリーに載らないため、スキャン時にパターンへ一致したものだけが file_count に入る。
        if (only_patterns.len > 0 and !pattern_filter.matchAnyIgnoreCase(only_patterns, name)) {
            const sub = try filterTree(allocator, child, exclude_patterns, only_patterns, min_size, max_size, older_days, now_sec);
            if (sub.children.len == 0 and sub.file_count == 0) {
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
        // --older: 配下ファイルの最大 mtime で判定する。
        // このディレクトリが新しくても、古い子孫は残す。
        const sub = try filterTree(allocator, child, exclude_patterns, only_patterns, min_size, max_size, older_days, now_sec);
        const self_old = age_filter.matchOlder(child.mtime, now_sec, older_days);
        if (older_days != null and !self_old and sub.children.len == 0) {
            order_changed = true;
            continue;
        }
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
        .dev = entry.dev,
        .ino = entry.ino,
    };
}

test "main compiles" {
    // placeholder test to satisfy `zig build test`
}

test "incomplete scan is a failed exit" {
    const name = "root";
    const root = types.DirEntry{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = 0,
        .file_count = 0,
        .dir_count = 0,
        .children = &.{},
        .depth = 0,
    };
    try std.testing.expect(!scanIsIncomplete(.{ .root = root }));
    try std.testing.expect(scanIsIncomplete(.{ .root = root, .perm_errors = 1 }));
    try std.testing.expect(scanIsIncomplete(.{ .root = root, .skip_errors = 1 }));
}

// Issue #99: パスにアクセスできないときは Zig のエラー名ではなく対象と理由を出す。
test "access errors name the path and a reason" {
    var buf: [160]u8 = undefined;
    const missing = try formatLabeled(&buf, "sz: cannot access '", "/nonexistent", error.FileNotFound);
    try std.testing.expectEqualStrings(
        "sz: cannot access '/nonexistent': No such file or directory\n",
        missing,
    );
    try std.testing.expect(std.mem.indexOf(u8, missing, "FileNotFound") == null);

    const file = try formatLabeled(&buf, "sz: cannot access '", "README.md", error.NotDir);
    try std.testing.expectEqualStrings(
        "sz: cannot access 'README.md': Not a directory\n",
        file,
    );
    try std.testing.expect(std.mem.indexOf(u8, file, "NotDir") == null);

    const hostile = try formatLabeled(&buf, "sz: cannot access '", "esc\x1b[2Jx", error.AccessDenied);
    try std.testing.expectEqualStrings(
        "sz: cannot access 'esc?[2Jx': Permission denied\n",
        hostile,
    );

    try std.testing.expectEqualStrings("No such file or directory", error_text.describe(error.FileNotFound));
    try std.testing.expectEqualStrings("Not a directory", error_text.describe(error.NotDir));
    try std.testing.expectEqualStrings("Unexpected error", error_text.describe(error.Unexpected));
    try std.testing.expect(error_text.isPathError(error.FileNotFound));
    try std.testing.expect(error_text.isPathError(error.NotDir));
    try std.testing.expect(!error_text.isPathError(error.OutOfMemory));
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

test "filterTree: older keeps old descendants when the parent is newer" {
    const now: i64 = 1_700_000_000;
    var old_child = fixtureEntry("oldchild", 400, 1, 0, &.{});
    old_child.mtime = now - 40 * 86400;
    var parent_children = [_]types.DirEntry{old_child};
    var parent = fixtureEntry("parent", 5_400, 3, 1, &parent_children);
    parent.mtime = now - 86400;
    var root_children = [_]types.DirEntry{parent};
    var root = fixtureEntry("root", 5_400, 3, 2, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{}, null, null, 30, now);

    try std.testing.expectEqual(@as(usize, 1), filtered.children.len);
    try std.testing.expectEqualStrings("parent", filtered.children[0].nameSlice());
    try std.testing.expectEqual(@as(usize, 1), filtered.children[0].children.len);
    try std.testing.expectEqualStrings("oldchild", filtered.children[0].children[0].nameSlice());
    try std.testing.expectEqual(@as(u64, 400), filtered.children[0].children[0].total_size);
    // 残したディレクトリの直下ファイルは合計に残る。
    try std.testing.expectEqual(@as(u64, 5_400), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 3), filtered.file_count);
}

test "filterTree: unknown mtime is not treated as old" {
    const now: i64 = 1_700_000_000;
    var unknown = fixtureEntry("unknown", 100, 1, 0, &.{});
    unknown.mtime = 0;
    var root_children = [_]types.DirEntry{unknown};
    var root = fixtureEntry("root", 100, 1, 1, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{}, null, null, 30, now);

    try std.testing.expectEqual(@as(usize, 0), filtered.children.len);
    try std.testing.expectEqual(@as(u64, 0), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 0), filtered.file_count);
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
    try std.testing.expectEqual(root.children.ptr, filtered.children.ptr);
}

test "filterTree: no filters does not allocate a copy" {
    const child = fixtureEntry("a", 10, 1, 0, &.{});
    var root_children = [_]types.DirEntry{child};
    var root = fixtureEntry("root", 10, 1, 1, &root_children);

    const filtered = try filterTree(std.testing.allocator, &root, &.{}, &.{}, null, null, null, 0);
    try std.testing.expectEqual(root.children.ptr, filtered.children.ptr);
    try std.testing.expectEqual(root.total_size, filtered.total_size);
    try std.testing.expectEqual(root.file_count, filtered.file_count);
}

fn writeTemp(dir: std.fs.Dir, name: []const u8, body: []const u8) !void {
    const file = try dir.createFile(name, .{});
    defer file.close();
    try file.writeAll(body);
}

// ファイルは DirEntry にならない。--only / media / logs はスキャン時にファイル名で絞り、
// 一致ファイルを持つディレクトリだけをツリーに残す。拡張子の大文字小文字は区別しない。
test "only and media/logs presets aggregate matching files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makeDir("logs");
    try tmp.dir.makeDir("media");
    try tmp.dir.makeDir("keep");
    {
        var logs = try tmp.dir.openDir("logs", .{});
        defer logs.close();
        try writeTemp(logs, "app.log", "logdata!"); // 8
        try writeTemp(logs, "DEBUG.LOG", "ZZ"); // 2
        try writeTemp(logs, "app.log.1", "rot1"); // 4
    }
    {
        var media = try tmp.dir.openDir("media", .{});
        defer media.close();
        try writeTemp(media, "x.mp4", "12345"); // 5
        try writeTemp(media, "photo.JPG", "ab"); // 2
    }
    {
        var keep = try tmp.dir.openDir("keep", .{});
        defer keep.close();
        try writeTemp(keep, "data.bin", "abcdef"); // 6
        try writeTemp(keep, "other.txt", "hi"); // 2
    }
    try writeTemp(tmp.dir, "notes.txt", "nope"); // 4
    try writeTemp(tmp.dir, "root.log", "xyz"); // 3

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const alloc = arena_inst.allocator();

    const log_only = [_][]const u8{"*.log"};
    const log_scan = try scanner.scan(alloc, path, .{
        .apparent = true,
        .jobs = 2,
        .only_patterns = &log_only,
    });
    const log_filtered = try filterTree(alloc, &log_scan.root, &.{}, &log_only, null, null, null, 0);
    // app.log + DEBUG.LOG + root.log。app.log.1 / mp4 / notes は含めない。
    try std.testing.expectEqual(@as(u64, 13), log_filtered.total_size);
    try std.testing.expectEqual(@as(u32, 3), log_filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), log_filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), log_filtered.children.len);
    try std.testing.expectEqualStrings("logs", log_filtered.children[0].nameSlice());
    try std.testing.expectEqual(@as(u64, 10), log_filtered.children[0].total_size);
    try std.testing.expectEqual(@as(u32, 2), log_filtered.children[0].file_count);

    var json_out: std.ArrayList(u8) = .{};
    defer json_out.deinit(alloc);
    try json_export.render(json_out.writer(alloc), alloc, &log_filtered, .{
        .root_path = path,
        .scan_time_ms = 0,
    });
    try std.testing.expect(std.mem.indexOf(u8, json_out.items, "\"path\": \"logs\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_out.items, "\"total_size\": 13") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_out.items, "\"path\": \"media\"") == null);

    const media_scan = try scanner.scan(alloc, path, .{
        .apparent = true,
        .jobs = 2,
        .only_patterns = &preset_mod.media_only,
    });
    const media_filtered = try filterTree(alloc, &media_scan.root, &.{}, &preset_mod.media_only, null, null, null, 0);
    // x.mp4 + photo.JPG。ログとテキストは含めない。
    try std.testing.expectEqual(@as(u64, 7), media_filtered.total_size);
    try std.testing.expectEqual(@as(u32, 2), media_filtered.file_count);
    try std.testing.expectEqual(@as(usize, 1), media_filtered.children.len);
    try std.testing.expectEqualStrings("media", media_filtered.children[0].nameSlice());
    try std.testing.expectEqual(@as(u64, 7), media_filtered.children[0].total_size);

    const logs_scan = try scanner.scan(alloc, path, .{
        .apparent = true,
        .jobs = 2,
        .only_patterns = &preset_mod.logs_only,
    });
    const logs_filtered = try filterTree(alloc, &logs_scan.root, &.{}, &preset_mod.logs_only, null, null, null, 0);
    // *.log と *.log.*。root.log を含む。
    try std.testing.expectEqual(@as(u64, 17), logs_filtered.total_size);
    try std.testing.expectEqual(@as(u32, 4), logs_filtered.file_count);
    try std.testing.expectEqual(@as(usize, 1), logs_filtered.children.len);
    try std.testing.expectEqualStrings("logs", logs_filtered.children[0].nameSlice());
    try std.testing.expectEqual(@as(u64, 14), logs_filtered.children[0].total_size);

    const keep_only = [_][]const u8{"keep"};
    const keep_scan = try scanner.scan(alloc, path, .{
        .apparent = true,
        .jobs = 2,
        .only_patterns = &keep_only,
    });
    const keep_filtered = try filterTree(alloc, &keep_scan.root, &.{}, &keep_only, null, null, null, 0);
    try std.testing.expectEqual(@as(u64, 8), keep_filtered.total_size);
    try std.testing.expectEqual(@as(u32, 2), keep_filtered.file_count);
    try std.testing.expectEqual(@as(usize, 1), keep_filtered.children.len);
    try std.testing.expectEqualStrings("keep", keep_filtered.children[0].nameSlice());
    try std.testing.expectEqual(@as(u64, 8), keep_filtered.children[0].total_size);
}

fn childNamed(entry: *const types.DirEntry, name: []const u8) ?*const types.DirEntry {
    for (entry.children) |*child| {
        if (std.mem.eql(u8, child.nameSlice(), name)) return child;
    }
    return null;
}

fn touchStamp(dir: std.fs.Dir, name: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try dir.realpath(name, &buf);
    const result = try std.process.Child.run(.{
        .allocator = std.testing.allocator,
        .argv = &.{ "touch", "-t", "202001010000", path },
    });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    switch (result.term) {
        .Exited => |code| if (code != 0) return error.TouchFailed,
        else => return error.TouchFailed,
    }
}

fn appendFile(dir: std.fs.Dir, name: []const u8, body: []const u8) !void {
    const file = try dir.openFile(name, .{ .mode = .write_only });
    defer file.close();
    try file.seekFromEnd(0);
    try file.writeAll(body);
}

// README: `--older 30d` は 30 日以上更新がないファイルを表示する。
// ディレクトリの mtime は中のファイルを書き換えても変わらない。
test "older judges by the newest file under the directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makeDir("fresh");
    {
        var fresh = try tmp.dir.openDir("fresh", .{});
        defer fresh.close();
        try writeTemp(fresh, "f", "x");
    }
    try touchStamp(tmp.dir, "fresh");
    try touchStamp(tmp.dir, "fresh/f");
    {
        var fresh = try tmp.dir.openDir("fresh", .{});
        defer fresh.close();
        // ファイルだけ更新する。ディレクトリの mtime は 2020 のまま。
        try appendFile(fresh, "f", "more");
    }

    try tmp.dir.makeDir("stale");
    {
        var stale = try tmp.dir.openDir("stale", .{});
        defer stale.close();
        try writeTemp(stale, "f", "old");
    }
    try touchStamp(tmp.dir, "stale");
    try touchStamp(tmp.dir, "stale/f");

    try tmp.dir.makePath("nested/oldsub");
    {
        var oldsub = try tmp.dir.openDir("nested/oldsub", .{});
        defer oldsub.close();
        try writeTemp(oldsub, "f", "ancient");
    }
    try touchStamp(tmp.dir, "nested/oldsub");
    try touchStamp(tmp.dir, "nested/oldsub/f");
    // 親ディレクトリに新しいファイルを置く。古い子ディレクトリは残す。
    try writeTemp(tmp.dir, "nested/recent.txt", "new!");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const alloc = arena_inst.allocator();
    const scanned = try scanner.scan(alloc, path, .{
        .apparent = true,
        .jobs = 2,
    });

    const now: i64 = @divTrunc(std.time.milliTimestamp(), 1000);
    const fresh_entry = childNamed(&scanned.root, "fresh") orelse return error.MissingFresh;
    const stale_entry = childNamed(&scanned.root, "stale") orelse return error.MissingStale;
    // ディレクトリ inode は 2020 年のままなので、ファイルの mtime でなければここが失敗する。
    try std.testing.expect(fresh_entry.mtime > now - 86400);
    try std.testing.expect(stale_entry.mtime < now - 30 * 86400);

    const filtered = try filterTree(alloc, &scanned.root, &.{}, &.{}, null, null, 30, now);
    try std.testing.expect(childNamed(&filtered, "fresh") == null);
    const stale_kept = childNamed(&filtered, "stale") orelse return error.MissingStale;
    try std.testing.expectEqual(@as(u64, 3), stale_kept.total_size);
    try std.testing.expectEqual(@as(u32, 1), stale_kept.file_count);

    const nested = childNamed(&filtered, "nested") orelse return error.MissingNested;
    const oldsub = childNamed(nested, "oldsub") orelse return error.MissingOldSub;
    try std.testing.expectEqual(@as(u64, 7), oldsub.total_size);
    // fresh (5) は落ち、stale (3) と nested の recent.txt (4) + ancient (7) が残る。
    try std.testing.expectEqual(@as(u64, 14), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 3), filtered.file_count);
}

// Issue #91: --preset dev の除外ディレクトリは走査しない。
// 除外した中の新しいファイルは、--older が使う親の更新時刻に影響しない。
test "dev preset exclude skips directories during scan" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("node_modules/noaccess");
    {
        var nm = try tmp.dir.openDir("node_modules", .{});
        defer nm.close();
        try writeTemp(nm, "new.js", "fresh");
    }
    {
        var denied_dir = try tmp.dir.openDir("node_modules/noaccess", .{});
        defer denied_dir.close();
        try writeTemp(denied_dir, "hidden.txt", "secret");
    }
    var denied_buf: [std.fs.max_path_bytes]u8 = undefined;
    const denied_path = try tmp.dir.realpath("node_modules/noaccess", &denied_buf);
    try std.posix.fchmodat(std.posix.AT.FDCWD, denied_path, 0o000, 0);
    defer std.posix.fchmodat(std.posix.AT.FDCWD, denied_path, 0o755, 0) catch {};

    try tmp.dir.makePath("src");
    {
        var src = try tmp.dir.openDir("src", .{});
        defer src.close();
        try writeTemp(src, "a.zig", "hello"); // 5
    }
    try touchStamp(tmp.dir, "src/a.zig");

    try tmp.dir.makePath(".git");
    {
        var git = try tmp.dir.openDir(".git", .{});
        defer git.close();
        try writeTemp(git, "config", "x");
    }
    try tmp.dir.makePath("build");
    {
        var build_dir = try tmp.dir.openDir("build", .{});
        defer build_dir.close();
        try writeTemp(build_dir, "out", "yyy");
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const alloc = arena_inst.allocator();

    const scanned = try scanner.scan(alloc, path, .{
        .apparent = true,
        .jobs = 4,
        .exclude_patterns = &preset_mod.dev_exclude,
    });
    try std.testing.expectEqual(@as(u32, 0), scanned.perm_errors);
    try std.testing.expectEqual(@as(u32, 0), scanned.skip_errors);
    try std.testing.expect(childNamed(&scanned.root, "node_modules") == null);
    try std.testing.expect(childNamed(&scanned.root, ".git") == null);
    try std.testing.expect(childNamed(&scanned.root, "build") == null);

    const now: i64 = @divTrunc(std.time.milliTimestamp(), 1000);
    const filtered = try filterTree(alloc, &scanned.root, &preset_mod.dev_exclude, &.{}, null, null, null, now);
    try std.testing.expectEqual(@as(u64, 5), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 1), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), filtered.children.len);
    try std.testing.expectEqualStrings("src", filtered.children[0].nameSlice());
    try std.testing.expect(filtered.mtime > 0);
    try std.testing.expect(filtered.mtime < now - 30 * 86400);
}

fn commaPatternList(buf: []u8, count: usize) []const u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (n < count) : (n += 1) {
        if (n != 0) {
            buf[i] = ',';
            i += 1;
        }
        buf[i] = 'p';
        i += 1;
    }
    return buf[0..i];
}

test "dev preset patterns fit in the buffer" {
    var parsed = try args_mod.parseSlice(&.{"--preset=dev"});
    try applyPreset(&parsed);
    try std.testing.expectEqual(@as(u8, @intCast(preset_mod.dev_exclude.len)), parsed.exclude_count);
    try std.testing.expectEqualStrings("node_modules", parsed.excludePatterns()[0]);
}

test "preset expansion past the pattern limit is an error" {
    var buf: [80]u8 = undefined;
    const overflow = args_mod.MAX_PATTERNS - preset_mod.dev_exclude.len + 1;
    const patterns = commaPatternList(&buf, overflow);
    var parsed = try args_mod.parseSlice(&.{ "--exclude", patterns, "--preset", "dev" });
    try std.testing.expectError(error.InvalidArgument, applyPreset(&parsed));

    var full = try args_mod.parseSlice(&.{ "--preset", "logs" });
    full.only_count = @intCast(args_mod.MAX_PATTERNS);
    try std.testing.expectError(error.InvalidArgument, applyPreset(&full));
}

test "preset expansion at the pattern limit succeeds" {
    var buf: [80]u8 = undefined;
    const room = args_mod.MAX_PATTERNS - preset_mod.dev_exclude.len;
    const patterns = commaPatternList(&buf, room);
    var parsed = try args_mod.parseSlice(&.{ "--exclude", patterns, "--preset", "dev" });
    try applyPreset(&parsed);
    try std.testing.expectEqual(@as(u8, @intCast(args_mod.MAX_PATTERNS)), parsed.exclude_count);
}
