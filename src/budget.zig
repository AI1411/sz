const std = @import("std");
const DirEntry = @import("types").DirEntry;
const size_fmt = @import("size_fmt");
const term_safe = @import("term_safe");

pub const Rule = struct {
    path: []const u8,
    limit: u64,
};

/// All strings and parsed values live in the caller's scan arena.
pub fn load(arena: std.mem.Allocator, path: []const u8) ![]const Rule {
    const data = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
    const config = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
    if (config != .object or config.object.count() == 0) return error.ExpectedDirectoryLimits;
    const rules = try arena.alloc(Rule, config.object.count());
    for (config.object.keys(), config.object.values(), rules) |key, value, *rule| {
        if (value != .string) return error.ExpectedSizeString;
        if (!std.mem.eql(u8, key, ".")) {
            var parts = std.mem.splitScalar(u8, key, '/');
            while (parts.next()) |part| {
                if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
                    return error.InvalidRelativePath;
            }
        }
        rule.* = .{ .path = key, .limit = try size_fmt.parse(value.string) };
    }
    return rules;
}

pub fn find(root: *const DirEntry, path: []const u8) ?*const DirEntry {
    if (std.mem.eql(u8, path, ".")) return root;
    var current = root;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        current = for (current.children) |*child| {
            if (std.mem.eql(u8, child.nameSlice(), part)) break child;
        } else return null;
    }
    return current;
}

pub fn check(writer: *std.Io.Writer, rule: Rule, measured: ?u64) !bool {
    try term_safe.write(writer, rule.path);
    const bytes = measured orelse {
        try writer.print("  missing / {d} bytes\n", .{rule.limit});
        return false;
    };
    const ok = bytes <= rule.limit;
    try writer.print("  {d} / {d} bytes  {s}\n", .{ bytes, rule.limit, if (ok) "OK" else "OVER" });
    return ok;
}
