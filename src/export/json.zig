const std = @import("std");
const types = @import("types");

/// スキャン結果を変えるオプション。スナップショットの前提として保存する。
pub const ScanOptions = struct {
    apparent: bool = false,
    follow_links: bool = false,
    cross_mount: bool = false,
    min_size: ?[]const u8 = null,
    max_size: ?[]const u8 = null,
    older: ?[]const u8 = null,
    exclude: []const []const u8 = &.{},
    only: []const []const u8 = &.{},
};

/// `--save` のときだけ JSON に足す、比較の前提。
pub const SnapshotMeta = struct {
    version: u32,
    absolute_path: []const u8,
    created_at_ms: i64,
    options: ScanOptions,
};

/// JSON 出力オプション
pub const JsonOptions = struct {
    /// スキャン対象ルートパス
    root_path: []const u8,
    /// スキャン所要時間 (ms)
    scan_time_ms: i64,
    /// 指定したとき、スナップショットの前提を JSON に書く。`--json` では null。
    snapshot: ?SnapshotMeta = null,
};

/// DirEntry ツリーを JSON 形式で writer に出力する。
pub fn render(
    writer: anytype,
    allocator: std.mem.Allocator,
    root: *const types.DirEntry,
    opts: JsonOptions,
) !void {
    try writer.writeAll("{\n");
    if (opts.snapshot) |meta| {
        try writer.print("  \"version\": {d},\n", .{meta.version});
        try writer.writeAll("  \"absolute_path\": ");
        try writeJsonString(writer, allocator, meta.absolute_path);
        try writer.writeAll(",\n");
        try writer.print("  \"created_at_ms\": {d},\n", .{meta.created_at_ms});
        try writer.writeAll("  \"options\": ");
        try writeScanOptions(writer, allocator, meta.options);
        try writer.writeAll(",\n");
    }
    try writer.writeAll("  \"root\": ");
    try writeJsonString(writer, allocator, opts.root_path);
    try writer.writeAll(",\n");
    try writer.print("  \"total_size\": {d},\n", .{root.total_size});
    try writer.print("  \"total_files\": {d},\n", .{root.file_count});
    try writer.print("  \"total_dirs\": {d},\n", .{root.dir_count});
    try writer.print("  \"scan_time_ms\": {d},\n", .{opts.scan_time_ms});
    try writer.writeAll("  \"entries\": ");
    try renderEntries(writer, allocator, root, "", root.total_size, 1);
    try writer.writeAll("\n}\n");
}

fn writeScanOptions(writer: anytype, allocator: std.mem.Allocator, options: ScanOptions) !void {
    try writer.writeAll("{\n");
    try writer.print("    \"apparent\": {s},\n", .{boolJson(options.apparent)});
    try writer.print("    \"follow_links\": {s},\n", .{boolJson(options.follow_links)});
    try writer.print("    \"cross_mount\": {s},\n", .{boolJson(options.cross_mount)});
    try writer.writeAll("    \"min\": ");
    try writeJsonOptionalString(writer, allocator, options.min_size);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"max\": ");
    try writeJsonOptionalString(writer, allocator, options.max_size);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"older\": ");
    try writeJsonOptionalString(writer, allocator, options.older);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"exclude\": ");
    try writeJsonStringArray(writer, allocator, options.exclude);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"only\": ");
    try writeJsonStringArray(writer, allocator, options.only);
    try writer.writeAll("\n  }");
}

fn boolJson(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn writeJsonOptionalString(writer: anytype, allocator: std.mem.Allocator, value: ?[]const u8) !void {
    if (value) |s| {
        try writeJsonString(writer, allocator, s);
    } else {
        try writer.writeAll("null");
    }
}

fn writeJsonStringArray(writer: anytype, allocator: std.mem.Allocator, items: []const []const u8) !void {
    try writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i != 0) try writer.writeAll(", ");
        try writeJsonString(writer, allocator, item);
    }
    try writer.writeByte(']');
}

/// 引用符と制御文字は `std.json` でエスケープする。不正な UTF-8 は U+FFFD に置換する。
fn writeJsonString(writer: anytype, allocator: std.mem.Allocator, value: []const u8) !void {
    if (std.unicode.utf8ValidateSlice(value)) {
        try writeEncodedJsonString(writer, value);
        return;
    }
    const replaced = try replaceInvalidUtf8(allocator, value);
    defer allocator.free(replaced);
    try writeEncodedJsonString(writer, replaced);
}

fn writeEncodedJsonString(writer: anytype, value: []const u8) !void {
    if (comptime @TypeOf(writer) == *std.Io.Writer) {
        std.json.Stringify.encodeJsonString(value, .{}, writer) catch |err| return err;
        return;
    }
    var scratch: [128]u8 = undefined;
    var adapter = writer.adaptToNewApi(&scratch);
    std.json.Stringify.encodeJsonString(value, .{}, &adapter.new_interface) catch |err| {
        if (adapter.err) |write_err| return write_err;
        return err;
    };
    adapter.new_interface.flush() catch |err| {
        if (adapter.err) |write_err| return write_err;
        return err;
    };
    if (adapter.err) |write_err| return write_err;
}

fn replaceInvalidUtf8(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < value.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(value[i]) catch {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + seq_len > value.len) {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
            continue;
        }
        const slice = value[i .. i + seq_len];
        _ = std.unicode.utf8Decode(slice) catch {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
            continue;
        };
        try out.appendSlice(allocator, slice);
        i += seq_len;
    }
    return out.toOwnedSlice(allocator);
}

fn renderEntries(
    writer: anytype,
    allocator: std.mem.Allocator,
    entry: *const types.DirEntry,
    parent_path: []const u8,
    root_total: u64,
    indent: u32,
) !void {
    try writer.writeAll("[\n");
    for (entry.children, 0..) |*child, i| {
        const name = child.nameSlice();
        // CSV と同じく、ルートからのパス。先頭の `./` は付けない。
        const path = if (parent_path.len == 0)
            try allocator.dupe(u8, name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent_path, name });
        defer allocator.free(path);

        // 割合は常にスキャン全体に対する値。CSV と揃える。
        const pct: f64 = if (root_total > 0)
            @as(f64, @floatFromInt(child.total_size)) / @as(f64, @floatFromInt(root_total)) * 100.0
        else
            0.0;

        try writeIndent(writer, indent + 1);
        try writer.writeAll("{\n");
        try writeIndent(writer, indent + 2);
        try writer.writeAll("\"name\": ");
        try writeJsonString(writer, allocator, name);
        try writer.writeAll(",\n");
        try writeIndent(writer, indent + 2);
        try writer.writeAll("\"path\": ");
        try writeJsonString(writer, allocator, path);
        try writer.writeAll(",\n");
        try writeIndent(writer, indent + 2);
        try writer.print("\"size\": {d},\n", .{child.total_size});
        try writeIndent(writer, indent + 2);
        try writer.print("\"percentage\": {d:.1},\n", .{pct});
        try writeIndent(writer, indent + 2);
        try writer.print("\"files\": {d},\n", .{child.file_count});
        try writeIndent(writer, indent + 2);
        try writer.print("\"dirs\": {d},\n", .{child.dir_count});
        try writeIndent(writer, indent + 2);
        try writer.writeAll("\"children\": ");
        if (child.children.len > 0) {
            try renderEntries(writer, allocator, child, path, root_total, indent + 2);
        } else {
            try writer.writeAll("[]");
        }
        try writer.writeByte('\n');

        try writeIndent(writer, indent + 1);
        if (i + 1 < entry.children.len) {
            try writer.writeAll("},\n");
        } else {
            try writer.writeAll("}\n");
        }
    }
    try writeIndent(writer, indent);
    try writer.writeByte(']');
}

fn writeIndent(writer: anytype, level: u32) !void {
    var i: u32 = 0;
    while (i < level) : (i += 1) {
        try writer.writeAll("  ");
    }
}

// ─── tests ───────────────────────────────────────────────────────────────────

test "render: empty root produces valid JSON" {
    const root_name = "root";
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 0,
        .file_count = 0,
        .dir_count = 0,
        .children = &.{},
        .depth = 0,
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{
        .root_path = "/tmp/test",
        .scan_time_ms = 5,
    });

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf.items, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try expectJsonString(obj.get("root") orelse return error.TestUnexpectedResult, "/tmp/test");
    try expectJsonInt(obj.get("total_size") orelse return error.TestUnexpectedResult, 0);
    try expectJsonInt(obj.get("total_files") orelse return error.TestUnexpectedResult, 0);
    try expectJsonInt(obj.get("total_dirs") orelse return error.TestUnexpectedResult, 0);
    try expectJsonInt(obj.get("scan_time_ms") orelse return error.TestUnexpectedResult, 5);
    const entries = switch (obj.get("entries") orelse return error.TestUnexpectedResult) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "render: child entry appears in JSON output" {
    const root_name = "root";
    const child_name = "node_modules";
    const child = types.DirEntry{
        .name = child_name.ptr,
        .name_len = @intCast(child_name.len),
        .total_size = 512 * 1024 * 1024,
        .file_count = 1000,
        .dir_count = 50,
        .children = &.{},
        .depth = 1,
    };
    var children = [_]types.DirEntry{child};
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 1024 * 1024 * 1024,
        .file_count = 1200,
        .dir_count = 60,
        .children = &children,
        .depth = 0,
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{
        .root_path = "/home/user",
        .scan_time_ms = 42,
    });

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf.items, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try expectJsonString(obj.get("root") orelse return error.TestUnexpectedResult, "/home/user");
    try expectJsonInt(obj.get("total_size") orelse return error.TestUnexpectedResult, 1024 * 1024 * 1024);
    try expectJsonInt(obj.get("scan_time_ms") orelse return error.TestUnexpectedResult, 42);
    const entries = switch (obj.get("entries") orelse return error.TestUnexpectedResult) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    const child_obj = switch (entries.items[0]) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try expectJsonString(child_obj.get("name") orelse return error.TestUnexpectedResult, "node_modules");
    try expectJsonString(child_obj.get("path") orelse return error.TestUnexpectedResult, "node_modules");
    try expectJsonInt(child_obj.get("size") orelse return error.TestUnexpectedResult, 512 * 1024 * 1024);
    try expectJsonInt(child_obj.get("files") orelse return error.TestUnexpectedResult, 1000);
    try expectJsonInt(child_obj.get("dirs") orelse return error.TestUnexpectedResult, 50);
    try expectPercentage(child_obj.get("percentage") orelse return error.TestUnexpectedResult, 50.0);
}

fn testDir(name: []const u8, size: u64) types.DirEntry {
    return .{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = size,
        .file_count = 1,
        .dir_count = 0,
        .children = &.{},
        .depth = 1,
    };
}

fn expectJsonInt(value: std.json.Value, expected: i64) !void {
    switch (value) {
        .integer => |n| try std.testing.expectEqual(expected, n),
        else => return error.TestUnexpectedResult,
    }
}

fn expectJsonString(value: std.json.Value, expected: []const u8) !void {
    switch (value) {
        .string => |s| try std.testing.expectEqualStrings(expected, s),
        else => return error.TestUnexpectedResult,
    }
}

test "render: escapes strings so output parses as JSON" {
    const injected = "a\",\"size\":0,\"x\":\"";
    const newline_name = "nl\nline2";
    const invalid_name = "bad\xff\xfe";
    const slash_name = "back\\slash";
    const unicode_name = "日本語";
    const nested_name = "inner\",\"size\":1";

    const nested_child = testDir(nested_name, 3);
    var nested_children = [_]types.DirEntry{nested_child};

    var injected_dir = testDir(injected, 11);
    injected_dir.dir_count = 1;
    injected_dir.children = &nested_children;

    var children = [_]types.DirEntry{
        injected_dir,
        testDir(newline_name, 12),
        testDir(invalid_name, 13),
        testDir(slash_name, 14),
        testDir(unicode_name, 15),
    };

    const root_name = "root";
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 100,
        .file_count = 5,
        .dir_count = 2,
        .children = &children,
        .depth = 0,
    };

    const root_path = "dir\"name\n\x01\xff";
    const absolute = "/tmp/a\"b";
    const exclude_pat = "foo\nbar";
    const only_pat = "quot\"e";

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{
        .root_path = root_path,
        .scan_time_ms = 7,
        .snapshot = .{
            .version = 1,
            .absolute_path = absolute,
            .created_at_ms = 42,
            .options = .{
                .min_size = "1\"k",
                .exclude = &.{exclude_pat},
                .only = &.{only_pat},
            },
        },
    });

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf.items, .{});
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };

    try expectJsonString(obj.get("root") orelse return error.TestUnexpectedResult, "dir\"name\n\x01\u{FFFD}");
    try expectJsonString(obj.get("absolute_path") orelse return error.TestUnexpectedResult, absolute);

    const options = switch (obj.get("options") orelse return error.TestUnexpectedResult) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try expectJsonString(options.get("min") orelse return error.TestUnexpectedResult, "1\"k");
    const exclude = switch (options.get("exclude") orelse return error.TestUnexpectedResult) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), exclude.items.len);
    try expectJsonString(exclude.items[0], exclude_pat);
    const only = switch (options.get("only") orelse return error.TestUnexpectedResult) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    try expectJsonString(only.items[0], only_pat);

    const entries = switch (obj.get("entries") orelse return error.TestUnexpectedResult) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 5), entries.items.len);

    const expected_paths = [_][]const u8{
        injected,
        newline_name,
        "bad\u{FFFD}\u{FFFD}",
        slash_name,
        unicode_name,
    };
    const expected_sizes = [_]i64{ 11, 12, 13, 14, 15 };
    for (entries.items, expected_paths, expected_sizes) |item, expected_path, expected_size| {
        const entry_obj = switch (item) {
            .object => |o| o,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expect(entry_obj.get("x") == null);
        try expectJsonString(entry_obj.get("name") orelse return error.TestUnexpectedResult, expected_path);
        try expectJsonString(entry_obj.get("path") orelse return error.TestUnexpectedResult, expected_path);
        switch (entry_obj.get("size") orelse return error.TestUnexpectedResult) {
            .integer => |n| try std.testing.expectEqual(expected_size, n),
            else => return error.TestUnexpectedResult,
        }
    }

    const first = switch (entries.items[0]) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    const kids = switch (first.get("children") orelse return error.TestUnexpectedResult) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), kids.items.len);
    const kid = switch (kids.items[0]) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try expectJsonString(kid.get("name") orelse return error.TestUnexpectedResult, nested_name);
    const nested_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ injected, nested_name });
    defer std.testing.allocator.free(nested_path);
    try expectJsonString(kid.get("path") orelse return error.TestUnexpectedResult, nested_path);
    switch (kid.get("size") orelse return error.TestUnexpectedResult) {
        .integer => |n| try std.testing.expectEqual(@as(i64, 3), n),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(kid.get("x") == null);
}

fn expectPercentage(value: std.json.Value, expected: f64) !void {
    switch (value) {
        .float => |n| try std.testing.expectApproxEqAbs(expected, n, 0.001),
        .integer => |n| try std.testing.expectApproxEqAbs(expected, @as(f64, @floatFromInt(n)), 0.001),
        else => return error.TestUnexpectedResult,
    }
}

test "render: name, root path, and root percentage match across nested entries" {
    const grand_name = "lib";
    const grand = testDir(grand_name, 100);
    var grand_children = [_]types.DirEntry{grand};

    var child = testDir("src", 400);
    child.children = &grand_children;
    var children = [_]types.DirEntry{child};

    const root_name = "root";
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 1000,
        .file_count = 4,
        .dir_count = 2,
        .children = &children,
        .depth = 0,
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{
        .root_path = "/var/log",
        .scan_time_ms = 1,
    });

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf.items, .{});
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    const entries = switch (obj.get("entries") orelse return error.TestUnexpectedResult) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    const src = switch (entries.items[0]) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try expectJsonString(src.get("name") orelse return error.TestUnexpectedResult, "src");
    try expectJsonString(src.get("path") orelse return error.TestUnexpectedResult, "src");
    try expectPercentage(src.get("percentage") orelse return error.TestUnexpectedResult, 40.0);

    const kids = switch (src.get("children") orelse return error.TestUnexpectedResult) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    const lib = switch (kids.items[0]) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try expectJsonString(lib.get("name") orelse return error.TestUnexpectedResult, "lib");
    try expectJsonString(lib.get("path") orelse return error.TestUnexpectedResult, "src/lib");
    // 親比なら 25.0。ルート比の 10.0 を CSV と揃える。
    try expectPercentage(lib.get("percentage") orelse return error.TestUnexpectedResult, 10.0);
}
