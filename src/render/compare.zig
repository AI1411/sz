/// compare.zig - スナップショット比較レンダラー (Issue #37)
///
/// 現在のスキャン結果と保存済みスナップショットを比較し、
/// 増減・NEW・DELETED を表示する。
const std = @import("std");
const types = @import("types");
const size_fmt = @import("size_fmt");
const snapshot_mod = @import("snapshot");
const term_safe = @import("term_safe");

const Growth = struct {
    path: []const u8,
    size: u64,
    delta: u64,

    fn descending(_: void, a: Growth, b: Growth) bool {
        if (a.delta != b.delta) return a.delta > b.delta;
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub fn renderGrowth(writer: anytype, allocator: std.mem.Allocator, current: *const types.DirEntry, snap: *const snapshot_mod.Snapshot) !void {
    var rows: std.ArrayList(Growth) = .{};
    defer {
        for (rows.items) |row| allocator.free(row.path);
        rows.deinit(allocator);
    }
    // ルート直下のファイルは子ディレクトリの差分に現れない。
    var direct = current.total_size;
    for (current.children) |child| direct -|= child.total_size;
    var old_direct = snap.total_size;
    for (snap.entries) |entry| old_direct -|= entry.size;
    if (direct > old_direct) {
        const path = try allocator.dupe(u8, "./ (direct files)");
        errdefer allocator.free(path);
        try rows.append(allocator, .{ .path = path, .size = direct, .delta = direct - old_direct });
    }
    try collectGrowth(allocator, &rows, current.children, snap.entries, "");
    std.mem.sort(Growth, rows.items, {}, Growth.descending);
    try writer.print("Total growth: +{d} bytes\n", .{current.total_size -| snap.total_size});
    if (rows.items.len > 0) try writer.writeAll("  CHANGE      SIZE        DIFF        NAME\n");
    for (rows.items) |row| try writeMarked(writer, "GROWTH", row.size, row.delta, row.path);
}

fn collectGrowth(allocator: std.mem.Allocator, rows: *std.ArrayList(Growth), children: []const types.DirEntry, previous: []const snapshot_mod.SnapshotEntry, prefix: []const u8) !void {
    var index = std.StringHashMap(snapshot_mod.SnapshotEntry).init(allocator);
    defer index.deinit();
    for (previous) |entry| try index.put(entry.path, entry);
    for (children) |*child| {
        const name = child.nameSlice();
        const prev = index.get(name);
        const delta = child.total_size -| if (prev) |entry| entry.size else 0;
        if (delta == 0 and child.children.len == 0) continue;
        const path = try joinDisplay(allocator, prefix, name);
        var retained = false;
        defer if (!retained) allocator.free(path);
        if (delta > 0) {
            try rows.append(allocator, .{ .path = path, .size = child.total_size, .delta = delta });
            retained = true;
        }
        try collectGrowth(allocator, rows, child.children, if (prev) |entry| entry.children else &.{}, path);
    }
}

/// 差分サイズを "+1.2 MB" / "-500 KB" 形式の文字列として buf に書き込む。
/// 戻り値は buf のスライス。
fn fmtDiff(buf: []u8, diff: i128) []const u8 {
    const abs: u64 = @intCast(@abs(diff));
    var abs_buf: [16]u8 = undefined;
    const abs_str = size_fmt.fmt(&abs_buf, abs);
    const sign: u8 = if (diff >= 0) '+' else '-';
    return std.fmt.bufPrint(buf, "{c}{s}", .{ sign, abs_str }) catch buf[0..0];
}

/// 変化率を "+34.2%" / "-15.0%" 形式の文字列として buf に書き込む。
fn fmtPct(buf: []u8, diff: i128, prev: u64) []const u8 {
    if (prev == 0) return std.fmt.bufPrint(buf, "N/A", .{}) catch "N/A";
    const pct = @as(f64, @floatFromInt(@abs(diff))) /
        @as(f64, @floatFromInt(prev)) * 100.0;
    const sign: u8 = if (diff >= 0) '+' else '-';
    return std.fmt.bufPrint(buf, "{c}{d:.1}%", .{ sign, pct }) catch buf[0..0];
}

/// 現在のスキャン結果とスナップショットを比較して差分テーブルを出力する。
/// 子エントリも再帰的に比較する。名前は `src/lib` のように親からの相対パスで出す。
pub fn render(
    writer: anytype,
    allocator: std.mem.Allocator,
    current: *const types.DirEntry,
    snap: *const snapshot_mod.Snapshot,
) !void {
    // ヘッダー: ルートパス、合計サイズ、差分
    var root_size_buf: [16]u8 = undefined;
    const root_size_str = size_fmt.fmt(&root_size_buf, current.total_size);

    const total_diff: i128 = @as(i128, @intCast(current.total_size)) -
        @as(i128, @intCast(snap.total_size));
    var diff_buf: [32]u8 = undefined;
    const diff_str = fmtDiff(&diff_buf, total_diff);

    try writer.writeAll("  ");
    try term_safe.write(writer, current.nameSlice());
    try writer.print("  ·  {s} ({s} since snapshot)\n\n", .{
        root_size_str,
        diff_str,
    });

    // テーブルヘッダー
    try writer.writeAll("  CHANGE      SIZE        DIFF        NAME\n");
    try writer.writeAll("  ─────────────────────────────────────────────────────\n");

    try renderLevel(writer, allocator, current.children, snap.entries, "");
}

fn renderLevel(
    writer: anytype,
    allocator: std.mem.Allocator,
    children: []const types.DirEntry,
    snap_entries: []const snapshot_mod.SnapshotEntry,
    prefix: []const u8,
) !void {
    var snap_index = std.StringHashMap(usize).init(allocator);
    defer snap_index.deinit();
    for (snap_entries, 0..) |entry, i| {
        try snap_index.put(entry.path, i);
    }

    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    for (children) |*child| {
        const name = child.nameSlice();
        try seen.put(name, {});
        const display = try joinDisplay(allocator, prefix, name);
        defer allocator.free(display);

        if (snap_index.get(name)) |idx| {
            const prev = snap_entries[idx];
            try writeSizeChange(writer, display, child.total_size, prev.size);
            if (child.children.len > 0 or prev.children.len > 0) {
                try renderLevel(writer, allocator, child.children, prev.children, display);
            }
        } else {
            // このノードごと新しい。子孫のサイズは total に含まれる。
            try writeMarked(writer, "NEW", child.total_size, @intCast(child.total_size), display);
        }
    }

    for (snap_entries) |entry| {
        if (seen.contains(entry.path)) continue;
        const display = try joinDisplay(allocator, prefix, entry.path);
        defer allocator.free(display);
        const del_diff: i128 = -@as(i128, @intCast(entry.size));
        var del_diff_buf: [32]u8 = undefined;
        const del_diff_str = fmtDiff(&del_diff_buf, del_diff);
        try writeRow(writer, "DELETED", "---", del_diff_str, display);
    }
}

fn joinDisplay(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
}

fn writeSizeChange(writer: anytype, name: []const u8, current_size: u64, prev_size: u64) !void {
    var size_buf: [16]u8 = undefined;
    const size_str = size_fmt.fmt(&size_buf, current_size);
    const diff: i128 = @as(i128, @intCast(current_size)) - @as(i128, @intCast(prev_size));
    var diff_row_buf: [32]u8 = undefined;
    const diff_row_str = fmtDiff(&diff_row_buf, diff);

    if (diff == 0) {
        try writeRow(writer, "unchanged", size_str, diff_row_str, name);
        return;
    }

    var pct_buf: [16]u8 = undefined;
    const pct_str = fmtPct(&pct_buf, diff, prev_size);
    try writeRow(writer, pct_str, size_str, diff_row_str, name);
}

fn writeMarked(writer: anytype, label: []const u8, size: u64, diff: i128, name: []const u8) !void {
    var size_buf: [16]u8 = undefined;
    const size_str = size_fmt.fmt(&size_buf, size);
    var diff_buf: [32]u8 = undefined;
    const diff_str = fmtDiff(&diff_buf, diff);
    try writeRow(writer, label, size_str, diff_str, name);
}

fn writeRow(writer: anytype, label: []const u8, size_str: []const u8, diff_str: []const u8, name: []const u8) !void {
    try writer.print("  {s:<10}  {s:>9}  {s:>10}  ", .{ label, size_str, diff_str });
    try term_safe.write(writer, name);
    try writer.writeByte('\n');
}

// ─── tests ───────────────────────────────────────────────────────────────────

test "render: compare shows NEW and unchanged entries" {
    const root_name = "project";
    const child1_name = "node_modules";
    const child2_name = "src";
    const child1 = types.DirEntry{
        .name = child1_name.ptr,
        .name_len = @intCast(child1_name.len),
        .total_size = 512 * 1024 * 1024,
        .file_count = 1000,
        .dir_count = 50,
        .children = &.{},
        .depth = 1,
    };
    const child2 = types.DirEntry{
        .name = child2_name.ptr,
        .name_len = @intCast(child2_name.len),
        .total_size = 10 * 1024 * 1024,
        .file_count = 100,
        .dir_count = 10,
        .children = &.{},
        .depth = 1,
    };
    var children = [_]types.DirEntry{ child1, child2 };
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 522 * 1024 * 1024,
        .file_count = 1100,
        .dir_count = 60,
        .children = &children,
        .depth = 0,
    };

    // スナップショット: node_modules のみ存在
    const snap_entries = [_]snapshot_mod.SnapshotEntry{
        .{ .path = "node_modules", .size = 512 * 1024 * 1024, .children = &.{} },
    };
    const snap = snapshot_mod.Snapshot{
        .root_path = "/home/user/project",
        .total_size = 512 * 1024 * 1024,
        .entries = @constCast(&snap_entries),
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, &snap);

    const output = buf.items;
    // node_modules は unchanged (同サイズ)
    try std.testing.expect(std.mem.indexOf(u8, output, "unchanged") != null);
    // src は NEW
    try std.testing.expect(std.mem.indexOf(u8, output, "NEW") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "src") != null);
}

test "render: compare shows DELETED entries" {
    const root_name = "project";
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 0,
        .file_count = 0,
        .dir_count = 0,
        .children = &.{},
        .depth = 0,
    };

    // スナップショット: tmp が存在
    const snap_entries = [_]snapshot_mod.SnapshotEntry{
        .{ .path = "tmp", .size = 1024 * 1024, .children = &.{} },
    };
    const snap = snapshot_mod.Snapshot{
        .root_path = "/home/user/project",
        .total_size = 1024 * 1024,
        .entries = @constCast(&snap_entries),
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, &snap);

    const output = buf.items;
    try std.testing.expect(std.mem.indexOf(u8, output, "DELETED") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "tmp") != null);
}

fn namedEntry(name: []const u8, total_size: u64, children: []types.DirEntry) types.DirEntry {
    return .{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = total_size,
        .file_count = 1,
        .dir_count = 0,
        .children = children,
        .depth = 1,
    };
}

// トップレベルの合計が同じでも、孫の増減・追加・削除を出す。
test "render: compare reports nested changes" {
    const lib_name = "lib";
    const fresh_name = "fresh";
    const lib = namedEntry(lib_name, 80, &.{});
    const fresh = namedEntry(fresh_name, 20, &.{});
    var src_children = [_]types.DirEntry{ lib, fresh };
    const src_name = "src";
    var src = namedEntry(src_name, 100, &src_children);
    src.dir_count = 1;
    var root_children = [_]types.DirEntry{src};
    const root_name = "project";
    const root = namedEntry(root_name, 100, &root_children);

    var snap_src_children = [_]snapshot_mod.SnapshotEntry{
        .{ .path = "lib", .size = 40, .children = &.{} },
        .{ .path = "other", .size = 60, .children = &.{} },
    };
    var snap_entries = [_]snapshot_mod.SnapshotEntry{
        .{ .path = "src", .size = 100, .children = &snap_src_children },
    };
    const snap = snapshot_mod.Snapshot{
        .root_path = "/tmp/project",
        .absolute_path = "/tmp/project",
        .total_size = 100,
        .entries = &snap_entries,
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);
    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, &snap);

    const output = buf.items;
    try std.testing.expect(std.mem.indexOf(u8, output, "unchanged") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "src/lib") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "src/fresh") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "NEW") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "src/other") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "DELETED") != null);
}

test "render: control characters in directory names are visible" {
    const hostile = "esc\x1b[31mRED\x1b[2Jx";
    const child = namedEntry(hostile, 10, &.{});
    var children = [_]types.DirEntry{child};
    const root_name = "project";
    const root = namedEntry(root_name, 10, &children);

    const snap = snapshot_mod.Snapshot{
        .root_path = "/tmp/project",
        .total_size = 0,
        .entries = &.{},
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);
    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, &snap);

    try std.testing.expect(std.mem.indexOf(u8, buf.items, "esc?[31mRED?[2Jx") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, buf.items, 0x1b) == null);
}
