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

pub fn renderExtensions(writer: *std.Io.Writer, groups: []@import("../scanner/ranking.zig").Extensions.Group, total: u64) !void {
    const Group = @import("../scanner/ranking.zig").Extensions.Group;
    std.mem.sort(Group, groups, {}, Group.descending);
    if (groups.len == 0) return writer.writeAll("No matching entries\n");
    try writer.writeAll("        SIZE      FILES    SHARE  EXTENSION\n");
    for (groups) |group| {
        var buf: [16]u8 = undefined;
        const share = if (total == 0) 0 else 100 * @as(f64, @floatFromInt(group.size)) / @as(f64, @floatFromInt(total));
        try writer.print("{s:>12}  {d:>9}  {d:>6.1}%  ", .{ size_fmt.fmt(&buf, group.size), group.count, share });
        try term_safe.write(writer, if (group.suffix.len == 0) "(none)" else group.suffix);
        try writer.writeByte('\n');
    }
}

pub const Projects = struct {
    arena: std.mem.Allocator,
    rows: std.ArrayList(Row) = .{},

    pub fn collect(self: *Projects, dir: *const types.DirEntry, path: []const u8, parent: ?*Row) !void {
        var local = Row{ .path = path, .size = 0 };
        const owner = if (dir.git_root) &local else parent;
        if (!dir.git_root) {
            if (owner) |row| {
                for (cache_names) |name| {
                    if (std.mem.eql(u8, dir.nameSlice(), name)) {
                        row.size += dir.total_size;
                        return;
                    }
                }
            }
        }
        for (dir.children) |*child| {
            if (child.total_size == 0) continue;
            const child_path = try std.fs.path.join(self.arena, &.{ path, child.nameSlice() });
            try self.collect(child, child_path, owner);
        }
        if (local.size != 0) try self.rows.append(self.arena, local);
    }
};
