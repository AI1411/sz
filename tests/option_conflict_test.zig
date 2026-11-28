const std = @import("std");
const build_options = @import("build_options");

fn runSz(args: []const []const u8) !std.process.Child.RunResult {
    var argv_buf: [8][]const u8 = undefined;
    std.debug.assert(args.len + 1 <= argv_buf.len);
    argv_buf[0] = build_options.sz_exe;
    for (args, 0..) |arg, i| argv_buf[i + 1] = arg;
    return std.process.Child.run(.{
        .allocator = std.testing.allocator,
        .argv = argv_buf[0 .. args.len + 1],
    });
}

fn removedTempPath(buf: []u8) ![]const u8 {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const path = try tmp.dir.realpath(".", buf);
    const owned = try std.testing.allocator.dupe(u8, path);
    tmp.cleanup();
    return owned;
}

fn expectExit(result: std.process.Child.RunResult, code: u8) !void {
    switch (result.term) {
        .Exited => |actual| try std.testing.expectEqual(code, actual),
        else => return error.ChildSignaled,
    }
}

// Issue #100: `--json --csv` は JSON だけ出さず、走査前に拒否する。
test "json and csv conflict before a missing path is scanned" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const missing = try removedTempPath(&buf);
    defer std.testing.allocator.free(missing);

    const result = try runSz(&.{ "--json", "--csv", missing });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(
        "error: --json and --csv cannot be used together\n",
        result.stderr,
    );
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "cannot access") == null);
    try expectExit(result, 1);
}

// Issue #100: `--assert-max foo` は走査が終わってからではなく、その前に失敗する。
test "invalid assert-max is rejected before a missing path is scanned" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const missing = try removedTempPath(&buf);
    defer std.testing.allocator.free(missing);

    const result = try runSz(&.{ "--assert-max", "foo", missing });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings("error: invalid size value 'foo'\n", result.stderr);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "cannot access") == null);
    try expectExit(result, 1);
}

// Issue #100: 比較ファイルが無いときは、対象ディレクトリを走査する前に失敗する。
test "missing compare file is rejected before the scan path is opened" {
    var scan_buf: [std.fs.max_path_bytes]u8 = undefined;
    const missing_scan = try removedTempPath(&scan_buf);
    defer std.testing.allocator.free(missing_scan);
    var snap_buf: [std.fs.max_path_bytes]u8 = undefined;
    const missing_snap = try removedTempPath(&snap_buf);
    defer std.testing.allocator.free(missing_snap);

    const result = try runSz(&.{ "--compare", missing_snap, missing_scan });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    var expected_buf: [std.fs.max_path_bytes + 96]u8 = undefined;
    const expected = try std.fmt.bufPrint(
        &expected_buf,
        "sz: failed to load snapshot '{s}': No such file or directory\n",
        .{missing_snap},
    );
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings(expected, result.stderr);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, missing_scan) == null);
    try expectExit(result, 1);
}

// Issue #100: 上限以内なら --assert-max は --json を消さない。
test "assert-max under the limit still prints json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "a.txt", .data = "hello" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &buf);
    const result = try runSz(&.{ "--assert-max", "1TB", "--json", path });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"total_size\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "error:") == null);
    try expectExit(result, 0);
}

// 上限だけの指定は、従来どおり成功時にツリーを出さない。
test "assert-max alone stays quiet when under the limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "a.txt", .data = "hello" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &buf);
    const result = try runSz(&.{ "--assert-max", "1TB", path });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "exceeds limit") == null);
    try expectExit(result, 0);
}

test "assert-max over the limit exits before json output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "a.txt", .data = "hello" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &buf);
    const result = try runSz(&.{ "--assert-max", "1B", "--json", path });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "exceeds limit") != null);
    try expectExit(result, 1);
}

// --assert-max と -i は併用できる。端末が無いときは走査前に断る。
test "assert-max with interactive still requires a terminal before scanning" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const missing = try removedTempPath(&buf);
    defer std.testing.allocator.free(missing);

    const result = try runSz(&.{ "--assert-max", "1TB", "-i", missing });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings("sz: --interactive requires a terminal\n", result.stderr);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "cannot access") == null);
    try expectExit(result, 1);
}
