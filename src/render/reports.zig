const std = @import("std");
const types = @import("types");
const bar = @import("bar");
const size_fmt = @import("size_fmt");
const term_safe = @import("term_safe");
const Row = @import("../scanner/ranking.zig").Row;

pub const cache_names = [_][]const u8{
    "node_modules", ".zig-cache", "zig-cache", "target", "__pycache__", ".next", ".gradle",
};

pub const Caches = struct {
    rows: [cache_names.len]Row = undefined,
    len: usize = 0,
    total: u64 = 0,

    pub fn collect(self: *Caches, dir: *const types.DirEntry) void {
        for (cache_names) |name| {
            if (!std.mem.eql(u8, name, dir.nameSlice())) continue;
            self.total += dir.total_size;
            for (self.rows[0..self.len]) |*row| {
                if (std.mem.eql(u8, row.path, name)) {
                    row.size += dir.total_size;
                    return;
                }
            }
            self.rows[self.len] = .{ .path = name, .size = dir.total_size };
            self.len += 1;
            // 内側のキャッシュは外側の合計に含まれる。
            return;
        }
        for (dir.children) |*child| self.collect(child);
    }
};

pub fn render(rows: []Row, color: bool) !void {
    std.mem.sort(Row, rows, {}, Row.descending);
    var buffer: [8192]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buffer);
    const writer = &stdout.interface;
    if (rows.len == 0) try writer.writeAll("No matching entries\n");
    for (rows) |row| {
        const ratio = if (rows[0].size == 0) 0 else @as(f64, @floatFromInt(row.size)) / @as(f64, @floatFromInt(rows[0].size));
        var buf: [16]u8 = undefined;
        try writer.print("{s:>12}  ", .{size_fmt.fmt(&buf, row.size)});
        try bar.drawBar(writer, ratio, 20, color);
        try writer.writeAll("  ");
        try term_safe.write(writer, row.path);
        try writer.writeByte('\n');
    }
    try writer.flush();
}
