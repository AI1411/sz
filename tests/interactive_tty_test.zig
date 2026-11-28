const std = @import("std");
const build_options = @import("build_options");

const terminal_message = "sz: --interactive requires a terminal\n";

fn runSz(flag: []const u8, path: []const u8) !std.process.Child.RunResult {
    return std.process.Child.run(.{
        .allocator = std.testing.allocator,
        .argv = &.{ build_options.sz_exe, flag, path },
    });
}

fn expectTerminalRefusal(flag: []const u8, path: []const u8) !void {
    const result = try runSz(flag, path);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(terminal_message, result.stderr);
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

// Issue #98: 端末でない `-i` はスキャンせず、`error: Unexpected` を出さない。
test "non-tty -i exits before scanning a missing path" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try removedTempPath(&buf);
    defer std.testing.allocator.free(path);
    try expectTerminalRefusal("-i", path);
}

test "non-tty --interactive exits before scanning a missing path" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try removedTempPath(&buf);
    defer std.testing.allocator.free(path);
    try expectTerminalRefusal("--interactive", path);
}

test "non-tty -i does not report a terminal error after a real directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "a.txt", .data = "hello" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &buf);
    try expectTerminalRefusal("-i", path);
}
