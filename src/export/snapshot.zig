const std = @import("std");
const types = @import("types");
const json_export = @import("json_export");
const term_safe = @import("term_safe");

/// スナップショットの1エントリ（パスとサイズのペア）。
pub const SnapshotEntry = struct {
    path: []const u8,
    size: u64,
    children: []SnapshotEntry,
};

/// スナップショット JSON のスキーマ。前提（絶対パス・オプション）を含む。
pub const schema_version: u32 = 1;

/// 読み込んだスナップショットの全データ。
pub const Snapshot = struct {
    /// 0 は前提を記録していない古いスナップショット。
    version: u32 = 0,
    root_path: []const u8,
    absolute_path: ?[]const u8 = null,
    created_at_ms: ?i64 = null,
    options: ?json_export.ScanOptions = null,
    total_size: u64,
    entries: []SnapshotEntry,
};

/// JSON スナップショットファイルをロードする。
/// allocator はアリーナを推奨（Snapshot の全フィールドはアリーナ管理）。
pub fn load(allocator: std.mem.Allocator, path: []const u8) !Snapshot {
    const content = try std.fs.cwd().readFileAlloc(allocator, path, 512 * 1024 * 1024);
    defer allocator.free(content);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, content, .{});
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidSnapshot,
    };

    const root_val = obj.get("root") orelse return error.InvalidSnapshot;
    const root_path = try allocator.dupe(u8, switch (root_val) {
        .string => |s| s,
        else => return error.InvalidSnapshot,
    });

    const ts_val = obj.get("total_size") orelse return error.InvalidSnapshot;
    const total_size: u64 = switch (ts_val) {
        .integer => |n| if (n >= 0) @intCast(n) else return error.InvalidSnapshot,
        else => return error.InvalidSnapshot,
    };

    const entries_val = obj.get("entries") orelse return error.InvalidSnapshot;
    const entries_arr = switch (entries_val) {
        .array => |a| a,
        else => return error.InvalidSnapshot,
    };
    const entries = try parseSnapshotEntries(allocator, entries_arr.items);

    const version: u32 = if (obj.get("version")) |v| parseU32(v) orelse 0 else 0;
    const absolute_path: ?[]const u8 = if (obj.get("absolute_path")) |v| switch (v) {
        .string => |s| try allocator.dupe(u8, s),
        else => null,
    } else null;
    const created_at_ms: ?i64 = if (obj.get("created_at_ms")) |v| switch (v) {
        .integer => |n| n,
        else => null,
    } else null;
    const options: ?json_export.ScanOptions = if (obj.get("options")) |v|
        try parseScanOptions(allocator, v)
    else
        null;

    return Snapshot{
        .version = version,
        .root_path = root_path,
        .absolute_path = absolute_path,
        .created_at_ms = created_at_ms,
        .options = options,
        .total_size = total_size,
        .entries = entries,
    };
}

fn parseSnapshotEntries(allocator: std.mem.Allocator, items: []const std.json.Value) ![]SnapshotEntry {
    var list: std.ArrayList(SnapshotEntry) = .{};
    for (items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };

        const path_val = obj.get("path") orelse continue;
        const path = switch (path_val) {
            .string => |s| try allocator.dupe(u8, s),
            else => continue,
        };

        const size_val = obj.get("size") orelse continue;
        const size: u64 = switch (size_val) {
            .integer => |n| if (n >= 0) @intCast(n) else 0,
            else => 0,
        };

        var children: []SnapshotEntry = &.{};
        if (obj.get("children")) |c| {
            switch (c) {
                .array => |a| {
                    children = try parseSnapshotEntries(allocator, a.items);
                },
                else => {},
            }
        }

        try list.append(allocator, SnapshotEntry{
            .path = path,
            .size = size,
            .children = children,
        });
    }
    return list.toOwnedSlice(allocator);
}

/// 対象パスやスキャンオプションがスナップショットの前提と違うとき、警告を書く。
/// 前提が一致するときは何も書かない。
pub fn writeAssumptionWarnings(
    writer: anytype,
    snap: *const Snapshot,
    scan_path: []const u8,
    absolute_path: []const u8,
    options: json_export.ScanOptions,
) !void {
    if (snap.absolute_path) |recorded| {
        if (!std.mem.eql(u8, recorded, absolute_path)) {
            try writePathWarning(writer, recorded, absolute_path);
        }
    } else if (!std.mem.eql(u8, snap.root_path, scan_path)) {
        try writePathWarning(writer, snap.root_path, scan_path);
    }

    if (snap.options) |recorded| {
        try writeOptionDiff(writer, recorded, options);
    } else if (optionsAreSet(options)) {
        try writer.writeAll(
            "warning: snapshot does not record scan options, but this scan sets size or filter options\n",
        );
    }
}

fn writePathWarning(writer: anytype, recorded: []const u8, scanned: []const u8) !void {
    try writer.writeAll("warning: snapshot target '");
    try term_safe.write(writer, recorded);
    try writer.writeAll("' does not match scan target '");
    try term_safe.write(writer, scanned);
    try writer.writeAll("'\n");
}

fn writeOptionDiff(
    writer: anytype,
    recorded: json_export.ScanOptions,
    options: json_export.ScanOptions,
) !void {
    var names: [160]u8 = undefined;
    var used: usize = 0;
    appendDiff(&names, &used, recorded.apparent != options.apparent, "apparent");
    appendDiff(&names, &used, recorded.follow_links != options.follow_links, "follow_links");
    appendDiff(&names, &used, recorded.cross_mount != options.cross_mount, "cross_mount");
    appendDiff(&names, &used, !eqlOptStr(recorded.min_size, options.min_size), "min");
    appendDiff(&names, &used, !eqlOptStr(recorded.max_size, options.max_size), "max");
    appendDiff(&names, &used, !eqlOptStr(recorded.older, options.older), "older");
    appendDiff(&names, &used, !eqlPatterns(recorded.exclude, options.exclude), "exclude");
    appendDiff(&names, &used, !eqlPatterns(recorded.only, options.only), "only");
    if (used == 0) return;
    try writer.print("warning: snapshot scan options differ ({s})\n", .{names[0..used]});
}

fn appendDiff(buf: []u8, used: *usize, differ: bool, name: []const u8) void {
    if (!differ or used.* + name.len + 2 > buf.len) return;
    if (used.* != 0) {
        buf[used.*] = ',';
        buf[used.* + 1] = ' ';
        used.* += 2;
    }
    @memcpy(buf[used.*..][0..name.len], name);
    used.* += name.len;
}

fn eqlOptStr(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn eqlPatterns(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

fn optionsAreSet(options: json_export.ScanOptions) bool {
    return options.apparent or
        options.follow_links or
        options.cross_mount or
        options.min_size != null or
        options.max_size != null or
        options.older != null or
        options.exclude.len > 0 or
        options.only.len > 0;
}

fn parseU32(val: std.json.Value) ?u32 {
    return switch (val) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    };
}

fn parseScanOptions(allocator: std.mem.Allocator, val: std.json.Value) !json_export.ScanOptions {
    const obj = switch (val) {
        .object => |o| o,
        else => return error.InvalidSnapshot,
    };
    return .{
        .apparent = if (obj.get("apparent")) |v| parseBool(v) else false,
        .follow_links = if (obj.get("follow_links")) |v| parseBool(v) else false,
        .cross_mount = if (obj.get("cross_mount")) |v| parseBool(v) else false,
        .min_size = if (obj.get("min")) |v| try parseOptionalString(allocator, v) else null,
        .max_size = if (obj.get("max")) |v| try parseOptionalString(allocator, v) else null,
        .older = if (obj.get("older")) |v| try parseOptionalString(allocator, v) else null,
        .exclude = if (obj.get("exclude")) |v| try parseStringArray(allocator, v) else &.{},
        .only = if (obj.get("only")) |v| try parseStringArray(allocator, v) else &.{},
    };
}

fn parseBool(val: std.json.Value) bool {
    return switch (val) {
        .bool => |b| b,
        else => false,
    };
}

fn parseOptionalString(allocator: std.mem.Allocator, val: std.json.Value) !?[]const u8 {
    return switch (val) {
        .null => null,
        .string => |s| try allocator.dupe(u8, s),
        else => null,
    };
}

fn parseStringArray(allocator: std.mem.Allocator, val: std.json.Value) ![]const []const u8 {
    const items = switch (val) {
        .array => |a| a.items,
        else => return &.{},
    };
    var list: std.ArrayList([]const u8) = .{};
    for (items) |item| {
        switch (item) {
            .string => |s| try list.append(allocator, try allocator.dupe(u8, s)),
            else => {},
        }
    }
    return list.toOwnedSlice(allocator);
}

/// スキャン結果を JSON スナップショットファイルとして保存する。
/// `save_path` が "-" の場合は stdout へ出力する。
/// ファイルへ書くときは同じディレクトリの一時ファイルへ排他作成し、
/// 成功したときだけ `rename` で置き換える。保存先がシンボリックリンクでも
/// リンク先は上書きせず、リンク自体を置き換える。
pub fn save(
    allocator: std.mem.Allocator,
    root: *const types.DirEntry,
    root_path: []const u8,
    scan_time_ms: i64,
    save_path: []const u8,
    meta: json_export.SnapshotMeta,
) !void {
    const opts = json_export.JsonOptions{
        .root_path = root_path,
        .scan_time_ms = scan_time_ms,
        .snapshot = meta,
    };

    if (std.mem.eql(u8, save_path, "-")) {
        var out: std.ArrayList(u8) = .{};
        defer out.deinit(allocator);
        try json_export.render(out.writer(allocator), allocator, root, opts);
        try std.fs.File.stdout().writeAll(out.items);
        return;
    }

    var out: std.ArrayList(u8) = .{};
    defer out.deinit(allocator);
    try json_export.render(out.writer(allocator), allocator, root, opts);

    // createFile はリンクを辿って既存ファイルを切り詰める。一時ファイルへ書いて
    // rename すると、リンク先ではなく保存パス自体が置き換わる。
    var write_buf: [4096]u8 = undefined;
    var atomic_file = try std.fs.cwd().atomicFile(save_path, .{
        .write_buffer = &write_buf,
    });
    defer atomic_file.deinit();
    try atomic_file.file_writer.interface.writeAll(out.items);
    try atomic_file.finish();
}

// ─── tests ───────────────────────────────────────────────────────────────────

test "save: writes valid JSON snapshot to file" {
    const root_name = "project";
    const child_name = "src";
    const child = types.DirEntry{
        .name = child_name.ptr,
        .name_len = @intCast(child_name.len),
        .total_size = 4096,
        .file_count = 10,
        .dir_count = 2,
        .children = &.{},
        .depth = 1,
    };
    var children = [_]types.DirEntry{child};
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 8192,
        .file_count = 15,
        .dir_count = 3,
        .children = &children,
        .depth = 0,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const snap_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(snap_path);

    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/snapshot.json", .{snap_path});

    try save(std.testing.allocator, &root, "project", 30, full_path, .{
        .version = schema_version,
        .absolute_path = "/home/user/project",
        .created_at_ms = 1_700_000_000_000,
        .options = .{ .apparent = true },
    });

    // ファイルが存在し、JSON が有効であることを確認
    const content = try std.fs.cwd().readFileAlloc(std.testing.allocator, full_path, 1024 * 1024);
    defer std.testing.allocator.free(content);

    try std.testing.expect(content.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"root\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"entries\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"src\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"absolute_path\": \"/home/user/project\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"version\": 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"apparent\": true") != null);
}

test "save: does not follow a symlink onto an existing file" {
    const root_name = "project";
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 1,
        .file_count = 1,
        .dir_count = 1,
        .children = &.{},
        .depth = 0,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const victim = try tmp.dir.createFile("victim.txt", .{});
    try victim.writeAll("ORIGINAL");
    victim.close();
    try tmp.dir.symLink("victim.txt", "snap.json", .{});

    const snap_dir = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(snap_dir);

    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/snap.json", .{snap_dir});

    try save(std.testing.allocator, &root, "project", 30, full_path, .{
        .version = schema_version,
        .absolute_path = "/home/user/project",
        .created_at_ms = 1,
        .options = .{},
    });

    const victim_now = try tmp.dir.readFileAlloc(std.testing.allocator, "victim.txt", 1024);
    defer std.testing.allocator.free(victim_now);
    try std.testing.expectEqualStrings("ORIGINAL", victim_now);

    const st = try std.posix.fstatat(tmp.dir.fd, "snap.json", std.posix.AT.SYMLINK_NOFOLLOW);
    try std.testing.expect(std.posix.S.ISREG(st.mode));

    const content = try tmp.dir.readFileAlloc(std.testing.allocator, "snap.json", 1024 * 1024);
    defer std.testing.allocator.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"root\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "ORIGINAL") == null);
}

test "load: reads snapshot saved by save()" {
    const root_name = "project";
    const child_name = "src";
    const child = types.DirEntry{
        .name = child_name.ptr,
        .name_len = @intCast(child_name.len),
        .total_size = 4096,
        .file_count = 10,
        .dir_count = 2,
        .children = &.{},
        .depth = 1,
    };
    var children = [_]types.DirEntry{child};
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 8192,
        .file_count = 15,
        .dir_count = 3,
        .children = &children,
        .depth = 0,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const snap_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(snap_path);

    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/snap.json", .{snap_path});

    const exclude = [_][]const u8{"*.log"};
    try save(std.testing.allocator, &root, "project", 42, full_path, .{
        .version = schema_version,
        .absolute_path = "/home/user/project",
        .created_at_ms = 1_700_000_000_042,
        .options = .{
            .apparent = false,
            .older = "30d",
            .exclude = &exclude,
        },
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const snap = try load(arena.allocator(), full_path);
    try std.testing.expectEqual(@as(u32, schema_version), snap.version);
    try std.testing.expectEqualStrings("project", snap.root_path);
    try std.testing.expectEqualStrings("/home/user/project", snap.absolute_path.?);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_042), snap.created_at_ms.?);
    try std.testing.expectEqual(@as(u64, 8192), snap.total_size);
    try std.testing.expectEqual(@as(usize, 1), snap.entries.len);
    try std.testing.expectEqualStrings("src", snap.entries[0].path);
    try std.testing.expectEqual(@as(u64, 4096), snap.entries[0].size);
    const loaded = snap.options.?;
    try std.testing.expect(!loaded.apparent);
    try std.testing.expectEqualStrings("30d", loaded.older.?);
    try std.testing.expectEqual(@as(usize, 1), loaded.exclude.len);
    try std.testing.expectEqualStrings("*.log", loaded.exclude[0]);
}

test "load: invalid file returns error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const snap_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(snap_path);

    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/bad.json", .{snap_path});

    // not valid JSON snapshot
    const bad_file = try std.fs.cwd().createFile(full_path, .{});
    try bad_file.writeAll("{\"invalid\": true}");
    bad_file.close();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.InvalidSnapshot, load(arena.allocator(), full_path));
}

test "load: legacy snapshot without assumptions still loads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const snap_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(snap_path);

    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/legacy.json", .{snap_path});

    const file = try std.fs.cwd().createFile(full_path, .{});
    try file.writeAll(
        \\{
        \\  "root": "dirA",
        \\  "total_size": 10,
        \\  "entries": [{ "path": "src", "size": 10, "children": [{ "path": "lib", "size": 4, "children": [] }] }]
        \\}
    );
    file.close();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const snap = try load(arena.allocator(), full_path);
    try std.testing.expectEqual(@as(u32, 0), snap.version);
    try std.testing.expect(snap.absolute_path == null);
    try std.testing.expect(snap.options == null);
    try std.testing.expectEqual(@as(usize, 1), snap.entries[0].children.len);
    try std.testing.expectEqualStrings("lib", snap.entries[0].children[0].path);
}

fn collectWarnings(
    snap: *const Snapshot,
    scan_path: []const u8,
    absolute_path: []const u8,
    options: json_export.ScanOptions,
) ![]u8 {
    var buf: std.ArrayList(u8) = .{};
    errdefer buf.deinit(std.testing.allocator);
    try writeAssumptionWarnings(buf.writer(std.testing.allocator), snap, scan_path, absolute_path, options);
    return buf.toOwnedSlice(std.testing.allocator);
}

test "assumptions: different directory and options are warned" {
    const exclude = [_][]const u8{"node_modules"};
    const snap = Snapshot{
        .version = schema_version,
        .root_path = "dirA",
        .absolute_path = "/tmp/dirA",
        .created_at_ms = 1,
        .options = .{ .apparent = true, .exclude = &exclude },
        .total_size = 0,
        .entries = &.{},
    };
    const text = try collectWarnings(&snap, "dirB", "/tmp/dirB", .{});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "/tmp/dirA") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "/tmp/dirB") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "apparent") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "exclude") != null);
}

test "assumptions: matching path and options stay quiet" {
    const snap = Snapshot{
        .version = schema_version,
        .root_path = "dirA",
        .absolute_path = "/tmp/dirA",
        .options = .{},
        .total_size = 0,
        .entries = &.{},
    };
    const text = try collectWarnings(&snap, ".", "/tmp/dirA", .{});
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 0), text.len);
}

test "assumptions: legacy snapshot warns on a different path or new options" {
    const snap = Snapshot{
        .root_path = "dirA",
        .total_size = 0,
        .entries = &.{},
    };
    const path_warn = try collectWarnings(&snap, "dirB", "/tmp/dirB", .{});
    defer std.testing.allocator.free(path_warn);
    try std.testing.expect(std.mem.indexOf(u8, path_warn, "dirA") != null);
    try std.testing.expect(std.mem.indexOf(u8, path_warn, "dirB") != null);

    const option_warn = try collectWarnings(&snap, "dirA", "/tmp/dirA", .{ .apparent = true });
    defer std.testing.allocator.free(option_warn);
    try std.testing.expect(std.mem.indexOf(u8, option_warn, "does not record scan options") != null);

    const quiet = try collectWarnings(&snap, "dirA", "/tmp/dirA", .{});
    defer std.testing.allocator.free(quiet);
    try std.testing.expectEqual(@as(usize, 0), quiet.len);
}
