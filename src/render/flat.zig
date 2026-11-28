/// flat.zig - フラット表示モード (Issue #24)
///
/// ツリー構造を無視してディレクトリをサイズ降順でフラット表示する。
/// 全ディレクトリのパスは持たず、大きさ top のヒープで上位だけを残す。
/// パス文字列は、選ばれたエントリだけを経路スタックから組み立てる。
const std = @import("std");
const types = @import("types");
const size_fmt = @import("size_fmt");
const term_safe = @import("term_safe");
const ansi = @import("ansi");

pub const FlatOptions = struct {
    /// 表示する最大エントリ数（デフォルト: 10）
    top: u32 = 10,
    /// ディレクトリのパスとサイズに色を付ける
    color: bool = false,
};

/// ヒープに残したディレクトリ。名前のバイト列は DirEntry が所有する。
const Candidate = struct {
    parts: []const []const u8,
    size: u64,
    /// 深さ優先で訪れた順。同サイズでは先に見つけた方を残す。
    index: usize,
};

/// 根に置くほど「残したくない」か。サイズが小さい方、同サイズなら後から見つけた方。
fn isWorse(a: Candidate, b: Candidate) bool {
    if (a.size != b.size) return a.size < b.size;
    return a.index > b.index;
}

fn rankBefore(_: void, a: Candidate, b: Candidate) bool {
    if (a.size != b.size) return a.size > b.size;
    return a.index < b.index;
}

fn beats(size: u64, index: usize, worst: Candidate) bool {
    if (size != worst.size) return size > worst.size;
    return index < worst.index;
}

fn siftUp(items: []Candidate, start: usize) void {
    var i = start;
    while (i > 0) {
        const parent = (i - 1) / 2;
        if (!isWorse(items[i], items[parent])) break;
        std.mem.swap(Candidate, &items[i], &items[parent]);
        i = parent;
    }
}

fn siftDown(items: []Candidate, start: usize) void {
    var i = start;
    while (true) {
        const left = i * 2 + 1;
        if (left >= items.len) break;
        var worst = left;
        const right = left + 1;
        if (right < items.len and isWorse(items[right], items[left])) worst = right;
        if (!isWorse(items[worst], items[i])) break;
        std.mem.swap(Candidate, &items[i], &items[worst]);
        i = worst;
    }
}

/// 経路スタックのコピーを、上位 cap 件のヒープへ入れる。溢れた分の経路は解放する。
fn consider(
    allocator: std.mem.Allocator,
    heap: *std.ArrayList(Candidate),
    cap: usize,
    stack: []const []const u8,
    size: u64,
    index: usize,
) !void {
    if (cap == 0) return;
    if (heap.items.len == cap and !beats(size, index, heap.items[0])) return;

    const parts = try allocator.dupe([]const u8, stack);
    errdefer allocator.free(parts);

    if (heap.items.len < cap) {
        try heap.append(allocator, .{ .parts = parts, .size = size, .index = index });
        siftUp(heap.items, heap.items.len - 1);
        return;
    }

    const evicted = heap.items[0].parts;
    heap.items[0] = .{ .parts = parts, .size = size, .index = index };
    allocator.free(evicted);
    siftDown(heap.items, 0);
}

fn collect(
    allocator: std.mem.Allocator,
    entry: *const types.DirEntry,
    stack: *std.ArrayList([]const u8),
    heap: *std.ArrayList(Candidate),
    cap: usize,
    total: *usize,
) !void {
    for (entry.children) |*child| {
        const index = total.*;
        total.* += 1;
        try stack.append(allocator, child.nameSlice());
        defer _ = stack.pop();
        try consider(allocator, heap, cap, stack.items, child.total_size, index);
        try collect(allocator, child, stack, heap, cap, total);
    }
}

fn writePath(writer: anytype, parts: []const []const u8, use_color: bool) !void {
    if (use_color) try writer.writeAll(ansi.dir);
    try writer.writeByte('.');
    for (parts) |part| {
        try writer.writeByte('/');
        try term_safe.write(writer, part);
    }
    try writer.writeByte('/');
    if (use_color) try writer.writeAll(ansi.reset);
}

/// DirEntry ツリーをフラット表示する。
/// サイズの大きい順に最大 top 件を表示する。
pub fn render(
    writer: anytype,
    allocator: std.mem.Allocator,
    root: *const types.DirEntry,
    opts: FlatOptions,
    scan_time_ms: i64,
) !void {
    const cap: usize = opts.top;

    var stack: std.ArrayList([]const u8) = .{};
    defer stack.deinit(allocator);

    var heap: std.ArrayList(Candidate) = .{};
    defer {
        for (heap.items) |item| allocator.free(item.parts);
        heap.deinit(allocator);
    }

    var total: usize = 0;
    try collect(allocator, root, &stack, &heap, cap, &total);

    std.sort.block(Candidate, heap.items, {}, rankBefore);

    for (heap.items) |entry| {
        var size_buf: [16]u8 = undefined;
        const size_str = size_fmt.fmt(&size_buf, entry.size);
        try writer.writeAll("  ");
        try ansi.writePadded(writer, size_str, size_fmt.display_width, ansi.size_color, opts.color);
        try writer.writeAll("  ");
        try writePath(writer, entry.parts, opts.color);
        try writer.writeByte('\n');
    }

    try writer.print("\n  Showing top {d} of {d} dirs (--top N to change)\n", .{
        heap.items.len,
        total,
    });
    try writer.print("  {d}ms\n", .{scan_time_ms});
}

// ─── tests ───────────────────────────────────────────────────────────────────

fn makeEntry(name: []const u8, total_size: u64, children: []types.DirEntry) types.DirEntry {
    return types.DirEntry{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = total_size,
        .file_count = 0,
        .dir_count = 0,
        .children = children,
        .depth = 0,
    };
}

test "flat render: no children produces empty list" {
    const root = makeEntry(".", 1024, &.{});
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);

    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 10 }, 0);
    const out = fbs.getWritten();
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "Showing top 0 of 0"));
}

test "flat render: children sorted by size descending" {
    var children = [_]types.DirEntry{
        makeEntry("small", 100, &.{}),
        makeEntry("large", 500, &.{}),
        makeEntry("medium", 300, &.{}),
    };
    const root = makeEntry(".", 900, &children);

    var buf: [1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);

    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 10 }, 0);
    const out = fbs.getWritten();

    // "large" が "small" より前に出現する
    const large_pos = std.mem.indexOf(u8, out, "large").?;
    const small_pos = std.mem.indexOf(u8, out, "small").?;
    try std.testing.expect(large_pos < small_pos);
}

test "flat render: top limits output" {
    var children = [_]types.DirEntry{
        makeEntry("a", 300, &.{}),
        makeEntry("b", 200, &.{}),
        makeEntry("c", 100, &.{}),
    };
    const root = makeEntry(".", 600, &children);

    var buf: [1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);

    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 2 }, 0);
    const out = fbs.getWritten();

    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "Showing top 2 of 3"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "a"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "b"));
    try std.testing.expect(!std.mem.containsAtLeast(u8, out, 1, "./c"));
}

test "flat render: nested directories appear with path" {
    var grandchildren = [_]types.DirEntry{
        makeEntry("inner", 50, &.{}),
    };
    var children = [_]types.DirEntry{
        makeEntry("outer", 200, &grandchildren),
    };
    const root = makeEntry(".", 200, &children);

    var buf: [1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);

    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 10 }, 5);
    const out = fbs.getWritten();

    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "./outer/"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "./outer/inner/"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "Showing top 2 of 2"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "5ms"));
}

test "flat render: color paints directory paths and sizes" {
    var children = [_]types.DirEntry{
        makeEntry("child", 512, &.{}),
    };
    const root = makeEntry(".", 512, &children);

    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 10, .color = true }, 0);
    const out = fbs.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, out, ansi.size_color ++ "512 B" ++ ansi.reset) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, ansi.dir ++ "./child/" ++ ansi.reset) != null);
}

test "flat render: color keeps control characters in names visible" {
    const hostile = "esc\x1b[31mRED\x1b[2Jx";
    var children = [_]types.DirEntry{
        makeEntry(hostile, 10, &.{}),
    };
    const root = makeEntry(".", 10, &children);

    var buf: [1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 10, .color = true }, 0);
    const out = fbs.getWritten();
    const safe = "./esc?[31mRED?[2Jx/";
    try std.testing.expect(std.mem.indexOf(u8, out, ansi.dir ++ safe ++ ansi.reset) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[31m") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[2J") == null);
}

test "flat render: control characters in directory names are visible" {
    const hostile = "esc\x1b[31mRED\x1b[2Jx";
    var children = [_]types.DirEntry{
        makeEntry(hostile, 10, &.{}),
    };
    const root = makeEntry(".", 10, &children);

    var buf: [1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);

    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 10 }, 0);
    const out = fbs.getWritten();
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "./esc?[31mRED?[2Jx/"));
    try std.testing.expect(std.mem.indexOfScalar(u8, out, 0x1b) == null);
}

test "flat render: equal sizes keep earlier directories" {
    var children = [_]types.DirEntry{
        makeEntry("a", 10, &.{}),
        makeEntry("b", 10, &.{}),
        makeEntry("c", 10, &.{}),
    };
    const root = makeEntry(".", 30, &children);

    var buf: [1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);

    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 2 }, 0);
    const out = fbs.getWritten();

    const a_pos = std.mem.indexOf(u8, out, "./a/").?;
    const b_pos = std.mem.indexOf(u8, out, "./b/").?;
    try std.testing.expect(a_pos < b_pos);
    try std.testing.expect(std.mem.indexOf(u8, out, "./c/") == null);
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "Showing top 2 of 3"));
}

test "flat render: top zero counts directories without listing them" {
    var children = [_]types.DirEntry{
        makeEntry("a", 10, &.{}),
        makeEntry("b", 20, &.{}),
    };
    const root = makeEntry(".", 30, &children);

    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);

    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 0 }, 0);
    const out = fbs.getWritten();
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "Showing top 0 of 2"));
    try std.testing.expect(std.mem.indexOf(u8, out, "./a/") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "./b/") == null);
}

test "flat render: path is kept when an ancestor misses the top" {
    var leaf = [_]types.DirEntry{
        makeEntry("leaf", 9, &.{}),
    };
    var mid = [_]types.DirEntry{
        makeEntry("mid", 1, &leaf),
    };
    var children = [_]types.DirEntry{
        makeEntry("top", 1, &mid),
        makeEntry("side", 5, &.{}),
    };
    const root = makeEntry(".", 15, &children);

    var buf: [1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);

    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 2 }, 0);
    const out = fbs.getWritten();

    const leaf_pos = std.mem.indexOf(u8, out, "./top/mid/leaf/").?;
    const side_pos = std.mem.indexOf(u8, out, "./side/").?;
    try std.testing.expect(leaf_pos < side_pos);
    try std.testing.expect(std.mem.indexOf(u8, out, "./top/\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "./top/mid/\n") == null);
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "Showing top 2 of 4"));
}

const ByteBudget = struct {
    inner: std.mem.Allocator,
    current: usize = 0,
    peak: usize = 0,

    fn allocator(self: *ByteBudget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *ByteBudget = @ptrCast(@alignCast(ctx));
        const res = self.inner.rawAlloc(n, al, ra) orelse return null;
        self.current += n;
        self.peak = @max(self.peak, self.current);
        return res;
    }

    fn resize(ctx: *anyopaque, buf: []u8, al: std.mem.Alignment, nl: usize, ra: usize) bool {
        const self: *ByteBudget = @ptrCast(@alignCast(ctx));
        if (!self.inner.rawResize(buf, al, nl, ra)) return false;
        if (nl > buf.len) {
            self.current += nl - buf.len;
        } else {
            self.current -= buf.len - nl;
        }
        self.peak = @max(self.peak, self.current);
        return true;
    }

    fn remap(ctx: *anyopaque, buf: []u8, al: std.mem.Alignment, nl: usize, ra: usize) ?[*]u8 {
        const self: *ByteBudget = @ptrCast(@alignCast(ctx));
        const res = self.inner.rawRemap(buf, al, nl, ra) orelse return null;
        if (nl > buf.len) {
            self.current += nl - buf.len;
        } else {
            self.current -= buf.len - nl;
        }
        self.peak = @max(self.peak, self.current);
        return res;
    }

    fn free(ctx: *anyopaque, buf: []u8, al: std.mem.Alignment, ra: usize) void {
        const self: *ByteBudget = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(buf, al, ra);
        self.current -= @min(self.current, buf.len);
    }
};

test "flat render: live bytes stay bounded by the displayed count" {
    const dir_count = 64;
    var name_bufs: [dir_count][4]u8 = undefined;
    var children: [dir_count]types.DirEntry = undefined;
    for (&children, 0..) |*child, i| {
        const name = std.fmt.bufPrint(&name_bufs[i], "d{d:0>2}", .{i}) catch unreachable;
        // 後から訪れるほど大きい。毎回ヒープの根を入れ替える。
        child.* = makeEntry(name, @intCast(i + 1), &.{});
    }
    const root = makeEntry(".", 0, &children);

    var budget = ByteBudget{ .inner = std.testing.allocator };
    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);

    try render(fbs.writer(), budget.allocator(), &root, .{ .top = 2 }, 0);
    const out = fbs.getWritten();

    const later = std.mem.indexOf(u8, out, "./d63/").?;
    const earlier = std.mem.indexOf(u8, out, "./d62/").?;
    try std.testing.expect(later < earlier);
    try std.testing.expect(std.mem.indexOf(u8, out, "./d00/") == null);
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "Showing top 2 of 64"));
    // 全件のパスを確保すると、この本数では 1KB を超える。
    try std.testing.expect(budget.peak <= 1024);
    try std.testing.expectEqual(@as(usize, 0), budget.current);
}

test "flat render: size column aligns 100.0 MB with 1023.9 KB" {
    var children = [_]types.DirEntry{
        makeEntry("wide", 100 * 1024 * 1024, &.{}),
        makeEntry("nine", 1_048_474, &.{}),
    };
    const root = makeEntry(".", children[0].total_size + children[1].total_size, &children);

    var buf: [1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try render(fbs.writer(), std.testing.allocator, &root, .{ .top = 10, .color = false }, 0);
    const out = fbs.getWritten();
    try std.testing.expectEqual(try lineColumn(out, "./wide/"), try lineColumn(out, "./nine/"));
    try std.testing.expect(std.mem.indexOf(u8, out, "100.0 MB") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "1023.9 KB") != null);
}

fn lineColumn(out: []const u8, needle: []const u8) !usize {
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, needle)) |at| return at;
    }
    return error.TestUnexpectedResult;
}
