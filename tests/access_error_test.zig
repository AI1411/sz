const std = @import("std");
const build_options = @import("build_options");

fn runSz(path: []const u8) !std.process.Child.RunResult {
    return std.process.Child.run(.{
        .allocator = std.testing.allocator,
        .argv = &.{ build_options.sz_exe, path },
    });
}

fn expectAccessError(path: []const u8, reason: []const u8) !void {
    const result = try runSz(path);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    var expected_buf: [std.fs.max_path_bytes + 80]u8 = undefined;
    const expected = try std.fmt.bufPrint(
        &expected_buf,
        "sz: cannot access '{s}': {s}\n",
        .{ path, reason },
    );

    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(expected, result.stderr);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "FileNotFound") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "NotDir") == null);
    switch (result.term) {
        .Exited => |code| try std.testing.expectEqual(@as(u8, 1), code),
        else => return error.ChildSignaled,
    }
}

fn removedTempPath(buf: []u8) ![]const u8 {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const path = try tmp.dir.realpath(".", buf);
    const owned = try std.testing.allocator.dupe(u8, path);
    tmp.cleanup();
    return owned;
}

// Issue #99: 存在しないパスは `error: FileNotFound` ではなく対象と理由を出す。
test "missing path reports no such file or directory" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try removedTempPath(&buf);
    defer std.testing.allocator.free(path);
    try expectAccessError(path, "No such file or directory");
}

// Issue #99: ファイルを渡すと `error: NotDir` ではなくディレクトリでないことを出す。
test "file path reports not a directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "README.md", .data = "hello" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("README.md", &buf);
    try expectAccessError(path, "Not a directory");
}

test "directory scan does not report an access error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "a.txt", .data = "hello" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &buf);
    const result = try runSz(path);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "cannot access") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "FileNotFound") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "NotDir") == null);
    switch (result.term) {
        .Exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.ChildSignaled,
    }
}
