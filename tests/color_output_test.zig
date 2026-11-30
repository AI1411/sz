const std = @import("std");
const build_options = @import("build_options");

const dir_color = "\x1b[1;34m";
const size_color = "\x1b[33m";
const bar_filled = "\x1b[32m";
const bar_empty = "\x1b[90m";
const percent_color = "\x1b[36m";

fn runSz(args: []const []const u8, env: ?*std.process.EnvMap) !std.process.Child.RunResult {
    var argv_buf: [8][]const u8 = undefined;
    std.debug.assert(args.len + 1 <= argv_buf.len);
    argv_buf[0] = build_options.sz_exe;
    for (args, 0..) |arg, i| argv_buf[i + 1] = arg;
    return std.process.Child.run(.{
        .allocator = std.testing.allocator,
        .argv = argv_buf[0 .. args.len + 1],
        .env_map = env,
    });
}

fn expectExit(result: std.process.Child.RunResult, code: u8) !void {
    switch (result.term) {
        .Exited => |actual| try std.testing.expectEqual(code, actual),
        else => return error.ChildSignaled,
    }
}

fn prepare(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    try tmp.dir.makeDir("child");
    try tmp.dir.writeFile(.{ .sub_path = "child/file.txt", .data = "hello" });
    return tmp.dir.realpath(".", buf);
}

fn expectPlain(stdout: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, stdout, "child") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, stdout, 0x1b) == null);
}

fn expectColoredTree(stdout: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, stdout, dir_color ++ "child" ++ "\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, stdout, size_color) != null);
    try std.testing.expect(std.mem.indexOf(u8, stdout, bar_filled) != null or std.mem.indexOf(u8, stdout, bar_empty) != null);
    try std.testing.expect(std.mem.indexOf(u8, stdout, percent_color) != null);
}

// Issue #102: パイプ先の標準出力は端末ではないので、既定ではエスケープを出さない。
test "piped stdout has no color unless --color=always" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try prepare(&tmp, &buf);

    const plain = try runSz(&.{path}, null);
    defer std.testing.allocator.free(plain.stdout);
    defer std.testing.allocator.free(plain.stderr);
    try expectExit(plain, 0);
    try expectPlain(plain.stdout);

    const never = try runSz(&.{ "--color=never", path }, null);
    defer std.testing.allocator.free(never.stdout);
    defer std.testing.allocator.free(never.stderr);
    try expectExit(never, 0);
    try expectPlain(never.stdout);

    const always = try runSz(&.{ "--color=always", path }, null);
    defer std.testing.allocator.free(always.stdout);
    defer std.testing.allocator.free(always.stderr);
    try expectExit(always, 0);
    try expectColoredTree(always.stdout);

    const flat = try runSz(&.{ "--flat", "--color", "always", path }, null);
    defer std.testing.allocator.free(flat.stdout);
    defer std.testing.allocator.free(flat.stderr);
    try expectExit(flat, 0);
    try std.testing.expect(std.mem.indexOf(u8, flat.stdout, dir_color ++ "./child/" ++ "\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, flat.stdout, size_color) != null);

    const json = try runSz(&.{ "--json", "--color=always", path }, null);
    defer std.testing.allocator.free(json.stdout);
    defer std.testing.allocator.free(json.stderr);
    try expectExit(json, 0);
    try std.testing.expect(std.mem.indexOfScalar(u8, json.stdout, 0x1b) == null);
}

// Issue #102: 空でない NO_COLOR は auto を消し、--color=always はそれを上書きする。
test "NO_COLOR=1 disables auto and --color=always still colors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try prepare(&tmp, &buf);

    var env = try std.process.getEnvMap(std.testing.allocator);
    defer env.deinit();
    try env.put("NO_COLOR", "1");

    const auto = try runSz(&.{ "--color=auto", path }, &env);
    defer std.testing.allocator.free(auto.stdout);
    defer std.testing.allocator.free(auto.stderr);
    try expectExit(auto, 0);
    try expectPlain(auto.stdout);

    const always = try runSz(&.{ "--color=always", path }, &env);
    defer std.testing.allocator.free(always.stdout);
    defer std.testing.allocator.free(always.stderr);
    try expectExit(always, 0);
    try expectColoredTree(always.stdout);
}
