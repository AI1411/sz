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
    _ = allocator;
    try writer.writeAll("{\n");
    if (opts.snapshot) |meta| {
        try writer.print("  \"version\": {d},\n", .{meta.version});
        try writer.writeAll("  \"absolute_path\": ");
        try writeJsonString(writer, meta.absolute_path);
        try writer.writeAll(",\n");
        try writer.print("  \"created_at_ms\": {d},\n", .{meta.created_at_ms});
        try writer.writeAll("  \"options\": ");
        try writeScanOptions(writer, meta.options);
        try writer.writeAll(",\n");
    }
    try writer.writeAll("  \"root\": ");
    try writeJsonString(writer, opts.root_path);
    try writer.writeAll(",\n");
    try writer.print("  \"total_size\": {d},\n", .{root.total_size});
    try writer.print("  \"total_files\": {d},\n", .{root.file_count});
    try writer.print("  \"total_dirs\": {d},\n", .{root.dir_count});
    try writer.print("  \"scan_time_ms\": {d},\n", .{opts.scan_time_ms});
    try writer.writeAll("  \"entries\": ");
    try renderEntries(writer, root, root.total_size, 1);
    try writer.writeAll("\n}\n");
}

fn writeScanOptions(writer: anytype, options: ScanOptions) !void {
    try writer.writeAll("{\n");
    try writer.print("    \"apparent\": {s},\n", .{boolJson(options.apparent)});
    try writer.print("    \"follow_links\": {s},\n", .{boolJson(options.follow_links)});
    try writer.print("    \"cross_mount\": {s},\n", .{boolJson(options.cross_mount)});
    try writer.writeAll("    \"min\": ");
    try writeJsonOptionalString(writer, options.min_size);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"max\": ");
    try writeJsonOptionalString(writer, options.max_size);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"older\": ");
    try writeJsonOptionalString(writer, options.older);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"exclude\": ");
    try writeJsonStringArray(writer, options.exclude);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"only\": ");
    try writeJsonStringArray(writer, options.only);
    try writer.writeAll("\n  }");
}

fn boolJson(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn writeJsonOptionalString(writer: anytype, value: ?[]const u8) !void {
    if (value) |s| {
        try writeJsonString(writer, s);
    } else {
        try writer.writeAll("null");
    }
}

fn writeJsonStringArray(writer: anytype, items: []const []const u8) !void {
    try writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i != 0) try writer.writeAll(", ");
        try writeJsonString(writer, item);
    }
    try writer.writeByte(']');
}

fn writeJsonString(writer: anytype, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{@as(u16, c)});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

fn renderEntries(
    writer: anytype,
    entry: *const types.DirEntry,
    total_size: u64,
    indent: u32,
) !void {
    try writer.writeAll("[\n");
    for (entry.children, 0..) |*child, i| {
        try writeIndent(writer, indent + 1);
        try writer.writeAll("{\n");

        const pct: f64 = if (total_size > 0)
            @as(f64, @floatFromInt(child.total_size)) / @as(f64, @floatFromInt(total_size)) * 100.0
        else
            0.0;

        try writeIndent(writer, indent + 2);
        try writer.print("\"path\": \"{s}\",\n", .{child.nameSlice()});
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
            try renderEntries(writer, child, child.total_size, indent + 2);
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

    const json = buf.items;
    // 最低限の JSON フィールドが存在することを確認
    try std.testing.expect(std.mem.indexOf(u8, json, "\"root\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"total_size\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"total_files\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"total_dirs\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"scan_time_ms\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"entries\"") != null);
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

    const json = buf.items;
    try std.testing.expect(std.mem.indexOf(u8, json, "\"node_modules\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"files\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"dirs\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"percentage\"") != null);
}
