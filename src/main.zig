const budget = @import("budget.zig");
const std = @import("std");
const args_mod = @import("utils/args.zig");
const scanner = @import("scanner/parallel.zig");
const reports = @import("render/reports.zig");
const ranking_mod = @import("scanner/ranking.zig");
const tree = @import("render/tree.zig");
const flat = @import("render/flat.zig");
const compare_render = @import("render/compare.zig");
const tui = @import("render/tui.zig");
const size_fmt = @import("size_fmt");
const types = @import("types");
const age_filter = @import("filter/age.zig");
const tree_filter = @import("filter/tree.zig");
const preset_mod = @import("preset");
const json_export = @import("json_export");
const csv_export = @import("csv_export");
const snapshot = @import("snapshot");
const term_safe = @import("term_safe");
const error_text = @import("error_text");
const ansi = @import("ansi");
const build_options = @import("build_options");

/// TUI が raw モードのまま落ちると端末が壊れる。先に戻してから通常の panic 表示へ進む。
pub const panic = std.debug.FullPanic(panicRestoreTerminal);

fn panicRestoreTerminal(msg: []const u8, first_trace_addr: ?usize) noreturn {
    tui.restoreTerminal();
    std.debug.defaultPanic(msg, first_trace_addr);
}

const help_text =
    \\sz - directory size visualizer
    \\
    \\USAGE:
    \\  sz [OPTIONS] [PATH ...]
    \\
    \\ARGS:
    \\  PATH  Directories to scan (default: current directory, max 64)
    \\
    \\OPTIONS:
    \\  -d, --depth <N>        Max display depth (default: 3)
    \\  -t, --top <N>          Max entries per directory (default: 10)
    \\  -j, --jobs <N>         Parallel worker count (default: min(CPU, 8), max 4x CPU or 256)
    \\      --duplicates       Find identical files and sum redundant bytes
    \\      --files            Largest files across all directories (-t N)
    \\      --budget <JSON>    Check relative directory size limits
    \\      --group-by <MODE>  Group by cache, ext or project (Git cache totals)
    \\      --assert-growth SZ Exit 1 if total growth since --compare exceeds SZ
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
    \\      --                 End options; remaining arguments are paths
    \\
    \\  --name=value and attached short values (-d2) are accepted. Short flags
    \\  combine (-Lx). A lone -- ends options, so PATH may start with '-'.
    \\  --exclude and --only are repeatable and comma-separated. At most 32
    \\  patterns are accepted, including ones added by --preset. A pattern
    \\  cannot contain a comma. An option that takes one value cannot be repeated.
    \\
    \\  --compare, --save, --json, --csv, -i, and --flat cannot be combined.
    \\  --duplicates, --files, --group-by and multiple paths are also exclusive outputs.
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
    \\     or --assert-max or --assert-growth was exceeded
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
        const out = std.fs.File.stdout();
        try out.writeAll("sz ");
        try out.writeAll(build_options.version);
        try out.writeAll("\n");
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

    // --older の日数をパース
    const older_days: ?u32 = if (parsed.older_str) |s| age_filter.parseDays(s) catch blk: {
        std.debug.print("error: invalid older value '{s}' (expected e.g. 30d)\n", .{s});
        std.process.exit(1);
        break :blk null;
    } else null;

    // TUI は端末が無いと raw モードに入れない。走査してから tcgetattr が落ちると
    // `error: Unexpected` になるので、スキャンの前に断る。
    if (parsed.output == .interactive and !tui.terminalAvailable()) {
        std.debug.print("{s}", .{tui.interactive_requires_terminal_message});
        std.process.exit(1);
    }

    // --compare のファイルは走査が終わってからではなく、ここで開けることを確認する。
    if (parsed.output == .compare) {
        const cp = parsed.output.compare;
        args_mod.ensureCompareFile(cp) catch |err| {
            reportLabeled("sz: failed to load snapshot '", cp, err);
            std.process.exit(1);
        };
    }

    const rules = if (parsed.output == .budget) budget.load(allocator, parsed.output.budget) catch |err| {
        reportLabeled("sz: invalid budget '", parsed.output.budget, err);
        std.process.exit(1);
    } else &.{};
    const filters = Filters{ .min = parsed.min_size, .max = parsed.max_size, .days = older_days };
    if (parsed.output == .multiple) {
        const rows = try allocator.alloc(ranking_mod.Row, parsed.paths.len);
        var incomplete = false;
        for (parsed.paths.items[0..parsed.paths.len], rows) |path, *row| {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const scan = try scanPath(scratch.allocator(), &parsed, path, filters, null);
            row.* = .{ .path = path, .size = scan.result.root.total_size };
            incomplete = incomplete or scanIsIncomplete(scan.result);
            checkLimit(&parsed, row.size);
        }
        try reports.render(rows, ansi.colorEnabled(parsed.color));
        if (incomplete) std.process.exit(1);
        return;
    }

    var ranking = ranking_mod.Ranking{
        .limit = parsed.top,
    };
    defer ranking.deinit();
    var report_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer report_arena.deinit();
    var extensions = ranking_mod.Extensions{ .arena = report_arena.allocator() };
    var candidates = @import("scanner/duplicates.zig").Candidates{ .arena = report_arena.allocator() };
    var report = ranking_mod.FileReport{
        .target = switch (parsed.output) {
            .ext => .{ .ext = &extensions },
            .duplicates => .{ .duplicates = &candidates },
            else => .{ .files = &ranking },
        },
        .min = parsed.min_size orelse 0,
        .max = parsed.max_size orelse std.math.maxInt(u64),
        .older_than = if (older_days) |days| std.time.timestamp() - @as(i64, days) * 86400 else null,
    };
    const scan = try scanPath(allocator, &parsed, parsed.path, filters, switch (parsed.output) {
        .files, .ext, .duplicates => &report,
        else => null,
    });
    var filtered_root = scan.result.root;
    const result = scan.result;
    const elapsed_ms = scan.elapsed_ms;
    var caches = reports.Caches{};
    if (parsed.output == .cache) caches.collect(&filtered_root);
    checkLimit(&parsed, switch (parsed.output) {
        .cache => caches.total,
        .duplicates => candidates.totalSize(),
        else => filtered_root.total_size,
    });

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const use_color = ansi.colorEnabled(parsed.color);
    switch (parsed.output) {
        .multiple => unreachable,
        .quiet => {},
        .budget => {
            var passed = true;
            for (rules) |rule| {
                const measured = try measureBudget(&parsed, filters, &filtered_root, rule);
                if (!try budget.check(&stdout_writer.interface, rule, measured)) passed = false;
            }
            if (!passed) {
                try stdout_writer.interface.flush();
                std.process.exit(1);
            }
        },
        .cache => try reports.render(caches.rows[0..caches.len], use_color),
        .project => {
            var projects = reports.Projects{ .arena = allocator };
            try projects.collect(&filtered_root, resolveAbsolute(allocator, parsed.path), null);
            try reports.render(projects.rows.items, use_color);
        },
        .duplicates => {
            if (!try candidates.render(&stdout_writer.interface, parsed.follow_links)) {
                try stdout_writer.interface.flush();
                std.process.exit(1);
            }
        },
        .ext => try reports.renderExtensions(&stdout_writer.interface, extensions.groups.values(), filtered_root.total_size),
        .files => try reports.render(ranking.heap.items, use_color),
        .compare => |cp| {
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

            if (parsed.growth_limit) |limit| {
                const growth = filtered_root.total_size -| snap.total_size;
                if (growth > limit) {
                    try compare_render.renderGrowth(&stdout_writer.interface, allocator, &filtered_root, &snap);
                    try stdout_writer.interface.flush();
                    std.debug.print("error: growth {d} bytes exceeds limit {d} bytes\n", .{ growth, limit });
                    std.process.exit(1);
                }
            }
            try compare_render.render(&stdout_writer.interface, allocator, &filtered_root, &snap);
        },
        .save => |sp| {
            try snapshot.save(allocator, &filtered_root, parsed.path, elapsed_ms, sp, .{
                .version = snapshot.schema_version,
                .absolute_path = resolveAbsolute(allocator, parsed.path),
                .created_at_ms = std.time.milliTimestamp(),
                .options = currentScanOptions(&parsed),
            });
        },
        .json => {
            try json_export.render(&stdout_writer.interface, allocator, &filtered_root, .{
                .root_path = parsed.path,
                .scan_time_ms = elapsed_ms,
            });
        },
        .csv => {
            try csv_export.render(&stdout_writer.interface, allocator, &filtered_root, .{
                .root_path = parsed.path,
            });
        },
        .interactive => {
            var exceeded: u64 = 0;
            tui.run(allocator, &filtered_root, parsed.path, Rescan{ .parsed = &parsed, .filters = filters, .exceeded = &exceeded }) catch |err| switch (err) {
                error.LimitExceeded => checkLimit(&parsed, exceeded),
                error.NotATerminal => {
                    std.debug.print("{s}", .{tui.interactive_requires_terminal_message});
                    std.process.exit(1);
                },
                else => return err,
            };
        },
        .flat => {
            try flat.render(&stdout_writer.interface, allocator, &filtered_root, .{
                .top = parsed.top,
                .color = use_color,
            }, elapsed_ms);
        },
        .tree => {
            try tree.render(&stdout_writer.interface, &filtered_root, .{
                .depth = parsed.depth,
                .top = parsed.top,
                .color = use_color,
                .bar_width = 20,
            }, elapsed_ms);
        },
    }
    try stdout_writer.interface.flush();
    exitIfScanIncomplete(result);
}

const Rescan = struct {
    exceeded: *u64,
    parsed: *const args_mod.Args,
    filters: Filters,

    pub fn read(self: Rescan, allocator: std.mem.Allocator, path: []const u8) !types.DirEntry {
        const scan = try scanPath(allocator, self.parsed, path, self.filters, null);
        if (scan.result.perm_errors != 0 or scan.result.skip_errors != 0) return error.IncompleteScan;
        if (self.parsed.assert_max) |limit| {
            if (scan.result.root.total_size > limit) {
                self.exceeded.* = scan.result.root.total_size;
                return error.LimitExceeded;
            }
        }
        return scan.result.root;
    }
};

const Filters = struct { min: ?u64, max: ?u64, days: ?u32 };
const Scan = struct { result: types.ScanResult, elapsed_ms: i64 };

fn scanPath(allocator: std.mem.Allocator, parsed: *const args_mod.Args, path: []const u8, filters: Filters, file_report: ?*ranking_mod.FileReport) !Scan {
    return scanWithOptions(allocator, parsed, path, filters, file_report, .{});
}

const Subtree = struct {
    name: ?[]const u8 = null,
    all_files: bool = false,
};

fn scanWithOptions(allocator: std.mem.Allocator, parsed: *const args_mod.Args, path: []const u8, filters: Filters, file_report: ?*ranking_mod.FileReport, subtree: Subtree) !Scan {
    const start_ms = std.time.milliTimestamp();
    // --exclude と --preset dev は走査前に渡す。一致したディレクトリは開かない。
    var result = scanner.scan(allocator, path, .{
        .follow_symlinks = parsed.follow_links,
        .cross_mount = parsed.cross_mount,
        .jobs = parsed.jobs,
        .root_name = subtree.name,
        .file_report = file_report,
        .projects = parsed.output == .project,
        .stable_hardlinks = parsed.output == .interactive,
        .cache_names = if (parsed.output == .cache or parsed.output == .project) &reports.cache_names else &.{},
        .apparent = parsed.apparent,
        .only_patterns = if (subtree.all_files) &.{} else parsed.onlyPatterns(),
        .exclude_patterns = parsed.excludePatterns(),
    }) catch |err| if (subtree.name != null or parsed.output == .interactive) return err else switch (err) {
        // スレッド起動失敗は scan 側が理由付きで出している。
        error.WorkerStartFailed => std.process.exit(1),
        else => {
            if (error_text.isPathError(err)) {
                reportCannotAccess(path, err);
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
    if (file_report == null) result.root = try tree_filter.filterTree(
        allocator,
        &result.root,
        parsed.excludePatterns(),
        parsed.onlyPatterns(),
        filters.min,
        filters.max,
        filters.days,
        now_sec,
    );

    return .{ .result = result, .elapsed_ms = elapsed_ms };
}

// Each directory needs its own hardlink set. A sibling can own the bytes
// in the global scan even if the budgeted directory also contains the file.
fn measureBudget(parsed: *const args_mod.Args, filters: Filters, root: *const types.DirEntry, rule: budget.Rule) !?u64 {
    const entry = budget.find(root, rule.path) orelse return null;
    if (entry == root) return root.total_size;
    if (!parsed.cross_mount and entry.dev != root.dev) return null;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const path = try std.fs.path.join(scratch.allocator(), &.{ parsed.path, rule.path });
    var subtree = Subtree{ .name = entry.nameSlice() };
    const pattern = @import("pattern");
    if (pattern.matchAnyIgnoreCase(parsed.onlyPatterns(), root.nameSlice())) subtree.all_files = true;
    var parts = std.mem.splitScalar(u8, rule.path, '/');
    while (parts.next()) |part| {
        if (pattern.matchAnyIgnoreCase(parsed.onlyPatterns(), part)) subtree.all_files = true;
    }
    const scan = scanWithOptions(scratch.allocator(), parsed, path, filters, null, subtree) catch |err| {
        reportCannotAccess(path, err);
        return null;
    };
    const measured = scan.result.root;
    if (scanIsIncomplete(scan.result) or entry.dev != measured.dev or entry.ino != measured.ino) return null;
    return measured.total_size;
}

fn checkLimit(parsed: *const args_mod.Args, total: u64) void {
    // --assert-max: フィルタ後の合計が閾値を超えた場合は exit 1
    if (parsed.assert_max) |assert_max| {
        if (total > assert_max) {
            var actual_buf: [16]u8 = undefined;
            var limit_buf: [16]u8 = undefined;
            std.debug.print("error: size {s} exceeds limit {s}\n", .{
                size_fmt.fmt(&actual_buf, total),
                size_fmt.fmt(&limit_buf, assert_max),
            });
            std.process.exit(1);
        }
    }
}

fn scanIsIncomplete(result: types.ScanResult) bool {
    return result.perm_errors > 0 or result.skip_errors > 0;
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
    const log_filtered = try tree_filter.filterTree(alloc, &log_scan.root, &.{}, &log_only, null, null, null, 0);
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
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_out.items, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    switch (obj.get("total_size") orelse return error.TestUnexpectedResult) {
        .integer => |n| try std.testing.expectEqual(@as(i64, 13), n),
        else => return error.TestUnexpectedResult,
    }
    const entries = switch (obj.get("entries") orelse return error.TestUnexpectedResult) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    const logs_entry = switch (entries.items[0]) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    switch (logs_entry.get("path") orelse return error.TestUnexpectedResult) {
        .string => |s| try std.testing.expectEqualStrings("logs", s),
        else => return error.TestUnexpectedResult,
    }
    switch (logs_entry.get("size") orelse return error.TestUnexpectedResult) {
        .integer => |n| try std.testing.expectEqual(@as(i64, 10), n),
        else => return error.TestUnexpectedResult,
    }

    const media_scan = try scanner.scan(alloc, path, .{
        .apparent = true,
        .jobs = 2,
        .only_patterns = &preset_mod.media_only,
    });
    const media_filtered = try tree_filter.filterTree(alloc, &media_scan.root, &.{}, &preset_mod.media_only, null, null, null, 0);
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
    const logs_filtered = try tree_filter.filterTree(alloc, &logs_scan.root, &.{}, &preset_mod.logs_only, null, null, null, 0);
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
    const keep_filtered = try tree_filter.filterTree(alloc, &keep_scan.root, &.{}, &keep_only, null, null, null, 0);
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

    const filtered = try tree_filter.filterTree(alloc, &scanned.root, &.{}, &.{}, null, null, 30, now);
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
    const filtered = try tree_filter.filterTree(alloc, &scanned.root, &preset_mod.dev_exclude, &.{}, null, null, null, now);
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
