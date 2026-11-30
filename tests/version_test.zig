const std = @import("std");
const build_options = @import("build_options");

fn runVersion(flag: []const u8) !std.process.Child.RunResult {
    return std.process.Child.run(.{
        .allocator = std.testing.allocator,
        .argv = &.{ build_options.sz_exe, flag },
    });
}

fn expectVersion(flag: []const u8) !void {
    const result = try runVersion(flag);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    var expected_buf: [128]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "sz {s}\n", .{build_options.version});
    try std.testing.expectEqualStrings(expected, result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
    switch (result.term) {
        .Exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.ChildSignaled,
    }
}

// Issue #107: 表示バージョンは build.zig.zon の .version だけを使う。
test "--version prints the package version" {
    try expectVersion("--version");
}

test "-V prints the package version" {
    try expectVersion("-V");
}
