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

/// 一括で読む上限。これを超えるファイルは `InvalidSnapshot`。
const max_snapshot_bytes: usize = 64 * 1024 * 1024;

/// `children` の最大段数。スキャン側の `DirEntry.depth` と同じ 255。
const max_entry_depth: u32 = 255;

/// JSON の `{` / `[` の最大ネスト。
/// ルートオブジェクトと `entries` 配列で 2 段、各エントリの object と `children` 配列で 2 段。
const max_json_depth: u32 = 2 + max_entry_depth * 2;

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
    const content = std.fs.cwd().readFileAlloc(allocator, path, max_snapshot_bytes) catch |err| {
        if (err == error.FileTooBig) return error.InvalidSnapshot;
        return err;
    };
    defer allocator.free(content);

    // 深いネストは JSON パーサに渡す前に拒否する。
    if (jsonNestingExceeds(content, max_json_depth)) return error.InvalidSnapshot;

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
    const entries = try parseSnapshotEntries(allocator, entries_arr.items, 1);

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

fn parseSnapshotEntries(allocator: std.mem.Allocator, items: []const std.json.Value, depth: u32) ![]SnapshotEntry {
    if (depth > max_entry_depth) return error.InvalidSnapshot;

    var list: std.ArrayList(SnapshotEntry) = .{};
    for (items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };

        // `name` はディレクトリ名。`path` はルートからのパス。比較は名前で揃える。
        const chosen: ?[]const u8 = blk: {
            if (obj.get("name")) |name_val| switch (name_val) {
                .string => |s| break :blk s,
                else => {},
            };
            if (obj.get("path")) |path_val| switch (path_val) {
                .string => |s| break :blk s,
                else => {},
            };
            break :blk null;
        };
        const path_src = chosen orelse continue;
        const path = try allocator.dupe(u8, path_src);

        const size_val = obj.get("size") orelse continue;
        const size: u64 = switch (size_val) {
            .integer => |n| if (n >= 0) @intCast(n) else 0,
            else => 0,
        };

        var children: []SnapshotEntry = &.{};
        if (obj.get("children")) |c| {
            switch (c) {
                .array => |a| {
                    // 空の children は葉なので、上限の段でも再帰しない。
                    if (a.items.len != 0) {
                        children = try parseSnapshotEntries(allocator, a.items, depth + 1);
                    }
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

/// 文字列の外にある `{` と `[` が `limit` を超えるとき true。
/// 超えたファイルは JSON パーサに渡さない。
fn jsonNestingExceeds(content: []const u8, limit: u32) bool {
    var depth: u32 = 0;
    var in_string = false;
    var escaped = false;
    for (content) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
                continue;
            }
            switch (byte) {
                '\\' => escaped = true,
                '"' => in_string = false,
                else => {},
            }
            continue;
        }
        switch (byte) {
            '"' => in_string = true,
            '{', '[' => {
                if (depth >= limit) return true;
                depth += 1;
            },
            '}', ']' => {
                if (depth != 0) depth -= 1;
            },
            else => {},
        }
    }
    return false;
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
        var stdout_buffer: [8192]u8 = undefined;
        var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
        try json_export.render(&stdout_writer.interface, allocator, root, opts);
        try stdout_writer.interface.flush();
        return;
    }

    // createFile はリンクを辿って既存ファイルを切り詰める。一時ファイルへ書いて
    // rename すると、リンク先ではなく保存パス自体が置き換わる。
    // JSON は一時ファイルのバッファへ直接書き、全文をメモリに溜めない。
    var write_buf: [8192]u8 = undefined;
    var atomic_file = try std.fs.cwd().atomicFile(save_path, .{
        .write_buffer = &write_buf,
    });
    defer atomic_file.deinit();
    try json_export.render(&atomic_file.file_writer.interface, allocator, root, opts);
    try atomic_file.file_writer.interface.flush();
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

test "load: nested snapshot keeps the directory name" {
    const lib_name = "lib";
    const lib = types.DirEntry{
        .name = lib_name.ptr,
        .name_len = @intCast(lib_name.len),
        .total_size = 4,
        .file_count = 1,
        .dir_count = 0,
        .children = &.{},
        .depth = 2,
    };
    var lib_children = [_]types.DirEntry{lib};
    const src_name = "src";
    const src = types.DirEntry{
        .name = src_name.ptr,
        .name_len = @intCast(src_name.len),
        .total_size = 10,
        .file_count = 2,
        .dir_count = 1,
        .children = &lib_children,
        .depth = 1,
    };
    var src_children = [_]types.DirEntry{src};
    const root_name = "project";
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 10,
        .file_count = 2,
        .dir_count = 2,
        .children = &src_children,
        .depth = 0,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const snap_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(snap_path);
    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/nested.json", .{snap_path});

    try save(std.testing.allocator, &root, "project", 1, full_path, .{
        .version = schema_version,
        .absolute_path = "/home/user/project",
        .created_at_ms = 1,
        .options = .{},
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const snap = try load(arena.allocator(), full_path);
    try std.testing.expectEqualStrings("src", snap.entries[0].path);
    try std.testing.expectEqualStrings("lib", snap.entries[0].children[0].path);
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

fn chainDirEntries(nodes: []types.DirEntry) types.DirEntry {
    const name = "n";
    for (nodes, 0..) |*node, i| {
        node.* = .{
            .name = name.ptr,
            .name_len = 1,
            .total_size = 1,
            .file_count = 0,
            .dir_count = if (i + 1 == nodes.len) 0 else 1,
            .children = if (i + 1 == nodes.len) &.{} else nodes[i + 1 .. i + 2],
            .depth = @intCast(@min(i + 1, std.math.maxInt(u8))),
        };
    }
    const root_name = "root";
    return .{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 1,
        .file_count = 0,
        .dir_count = 1,
        .children = nodes[0..1],
        .depth = 0,
    };
}

fn entryChainLen(entries: []const SnapshotEntry) usize {
    var n: usize = 0;
    var current = entries;
    while (current.len != 0) {
        n += 1;
        current = current[0].children;
    }
    return n;
}

fn saveChain(tmp: *std.testing.TmpDir, levels: usize) ![]u8 {
    const nodes = try std.testing.allocator.alloc(types.DirEntry, levels);
    defer std.testing.allocator.free(nodes);
    const root = chainDirEntries(nodes);

    const dir_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(dir_path);
    const full_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/chain-{d}.json", .{ dir_path, levels });
    errdefer std.testing.allocator.free(full_path);

    try save(std.testing.allocator, &root, "root", 1, full_path, .{
        .version = schema_version,
        .absolute_path = "/tmp/root",
        .created_at_ms = 1,
        .options = .{},
    });
    return full_path;
}

test "load: entry depth at the DirEntry limit still loads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const full_path = try saveChain(&tmp, max_entry_depth);
    defer std.testing.allocator.free(full_path);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const snap = try load(arena.allocator(), full_path);
    try std.testing.expectEqual(@as(usize, max_entry_depth), entryChainLen(snap.entries));
}

test "load: entry depth past the limit is InvalidSnapshot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const full_path = try saveChain(&tmp, max_entry_depth + 1);
    defer std.testing.allocator.free(full_path);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidSnapshot, load(arena.allocator(), full_path));
}

test "load: file over the size limit is InvalidSnapshot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(dir_path);
    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/huge.json", .{dir_path});

    const file = try std.fs.cwd().createFile(full_path, .{});
    defer file.close();
    try file.seekTo(max_snapshot_bytes);
    try file.writeAll("x");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidSnapshot, load(arena.allocator(), full_path));
}

test "load: braces inside strings do not count as nesting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(dir_path);
    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/braces.json", .{dir_path});

    const file = try std.fs.cwd().createFile(full_path, .{});
    try file.writeAll(
        \\{"root":"{[{","total_size":1,"entries":[{"path":"}][[[","size":1,"children":[]}]}
    );
    file.close();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const snap = try load(arena.allocator(), full_path);
    try std.testing.expectEqualStrings("{[{", snap.root_path);
    try std.testing.expectEqualStrings("}][[[", snap.entries[0].path);
}

test "json nesting scan rejects extreme depth and ignores strings" {
    const levels: usize = 100_000;
    const buf = try std.testing.allocator.alloc(u8, levels);
    defer std.testing.allocator.free(buf);
    @memset(buf, '[');
    try std.testing.expect(jsonNestingExceeds(buf, max_json_depth));

    const allowed = try std.testing.allocator.alloc(u8, max_json_depth);
    defer std.testing.allocator.free(allowed);
    @memset(allowed, '{');
    try std.testing.expect(!jsonNestingExceeds(allowed, max_json_depth));

    // エスケープされた引用符のあとに続く括弧は文字列の中なので段数に数えない。
    const prefix = "{\"root\":\"";
    const suffix = "\"}";
    const brackets: usize = 1000;
    const text = try std.testing.allocator.alloc(u8, prefix.len + 2 + brackets + suffix.len);
    defer std.testing.allocator.free(text);
    @memcpy(text[0..prefix.len], prefix);
    text[prefix.len] = '\\';
    text[prefix.len + 1] = '"';
    @memset(text[prefix.len + 2 .. prefix.len + 2 + brackets], '[');
    @memcpy(text[prefix.len + 2 + brackets ..], suffix);
    try std.testing.expect(!jsonNestingExceeds(text, max_json_depth));
}
