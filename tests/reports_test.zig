const std = @import("std");
const exe = @import("build_options").sz_exe;
const expect = std.testing.expect;

fn run(allocator: std.mem.Allocator, dir: std.fs.Dir, args: []const []const u8, expected: u8) ![]const u8 {
    const argv = try allocator.alloc([]const u8, args.len + 2);
    argv[0] = try std.fs.cwd().realpathAlloc(allocator, exe);
    argv[1] = "--apparent";
    @memcpy(argv[2..], args);
    const result = try std.process.Child.run(.{ .allocator = allocator, .argv = argv, .cwd_dir = dir });
    errdefer std.debug.print("{s}\n{s}\n", .{ result.stderr, result.stdout });
    try std.testing.expectEqual(expected, result.term.Exited);
    return result.stdout;
}

fn contains(output: []const u8, value: []const u8) bool {
    return std.mem.indexOf(u8, output, value) != null;
}

fn before(output: []const u8, first: []const u8, second: []const u8) !void {
    const a = std.mem.indexOf(u8, output, first) orelse return error.MissingFirst;
    const b = std.mem.indexOf(u8, output, second) orelse return error.MissingSecond;
    try expect(a < b);
}

test "growth limit uses net bytes, allows equality and shrinkage, sorts by change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try tmp.dir.makePath("dist/large");
    try tmp.dir.writeFile(.{ .sub_path = "dist/large/file", .data = "12345678" });
    _ = try run(alloc, tmp.dir, &.{ "--save", "base.json", "dist" }, 0);
    try tmp.dir.writeFile(.{ .sub_path = "dist/large/file", .data = "123456789" });
    try tmp.dir.makePath("dist/new/nested");
    try tmp.dir.writeFile(.{ .sub_path = "dist/new/nested/file", .data = "abc" });
    const out = try run(alloc, tmp.dir, &.{ "--compare", "base.json", "--assert-growth", "3B", "dist" }, 1);
    try expect(contains(out, "Total growth: +4 bytes"));
    try before(out, "new/nested", "large");
    _ = try run(alloc, tmp.dir, &.{ "--compare=base.json", "--assert-growth=4", "dist" }, 0);
    try tmp.dir.deleteTree("dist/large");
    _ = try run(alloc, tmp.dir, &.{ "--compare=base.json", "--assert-growth=0", "dist" }, 0);
}

test "file ranking applies file filters before global top and breaks ties by path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makeDir("sub");
    try tmp.dir.writeFile(.{ .sub_path = "sub/b.log", .data = "abc" });
    try tmp.dir.writeFile(.{ .sub_path = "a.log", .data = "xyz" });
    try tmp.dir.writeFile(.{ .sub_path = "c.log", .data = "123" });
    try tmp.dir.writeFile(.{ .sub_path = "big.log", .data = "12345" });
    try tmp.dir.writeFile(.{ .sub_path = "sub/z.LOG", .data = "1234" });
    try tmp.dir.writeFile(.{ .sub_path = "sub/hide.txt", .data = "1234" });
    const out = try run(arena.allocator(), tmp.dir, &.{ "--files", "-t2", "--only=*.log", "--max=4", "--assert-max=13" }, 0);
    try before(out, "/sub/z.LOG", "/a.log");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "\n"));
    _ = try run(arena.allocator(), tmp.dir, &.{ "--files", "-t1", "--assert-max=4" }, 1);
}

test "cache groups aggregate across projects and stop at the outermost cache" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makePath("a/node_modules/target");
    try tmp.dir.makePath("b/node_modules");
    try tmp.dir.makeDir(".zig-cache");
    try tmp.dir.writeFile(.{ .sub_path = "a/node_modules/target/f", .data = "1234" });
    try tmp.dir.writeFile(.{ .sub_path = "b/node_modules/f", .data = "12" });
    try tmp.dir.writeFile(.{ .sub_path = ".zig-cache/f", .data = "123" });
    try tmp.dir.writeFile(.{ .sub_path = "other", .data = "12345" });
    const out = try run(arena.allocator(), tmp.dir, &.{ "--group-by", "cache", "--assert-max=9" }, 0);
    try before(out, "node_modules", ".zig-cache");
    try expect(!contains(out, "target"));
    try expect(contains(out, "6 B"));
    try expect(contains(out, "50.0%"));
}

test "multiple paths are independent and use a common scale including empty directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makePath("root/sub");
    try tmp.dir.makeDir("-empty");
    try tmp.dir.writeFile(.{ .sub_path = "root/sub/f", .data = "123" });
    try tmp.dir.writeFile(.{ .sub_path = "root/f", .data = "abc" });
    const out = try run(arena.allocator(), tmp.dir, &.{ "root/sub", "root", "--", "-empty" }, 0);
    try before(out, "100.0%  root\n", "50.0%  root/sub\n");
    try expect(contains(out, "0.0%  -empty"));
    _ = try run(arena.allocator(), tmp.dir, &.{ "root", "missing" }, 1);
}

test "growth report identifies files at the scan root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makeDir("dist");
    _ = try run(arena.allocator(), tmp.dir, &.{ "--save=base.json", "dist" }, 0);
    try tmp.dir.writeFile(.{ .sub_path = "dist/app", .data = "abcd" });
    const out = try run(arena.allocator(), tmp.dir, &.{ "--compare=base.json", "--assert-growth=0", "dist" }, 1);
    try expect(contains(out, "+4 B  ./ (direct files)"));
}

test "cache totals include a file linked outside the cache" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makeDir("target");
    try tmp.dir.writeFile(.{ .sub_path = "outside", .data = "abcd" });
    try std.posix.linkat(tmp.dir.fd, "outside", tmp.dir.fd, "target/inside", 0);
    const out = try run(arena.allocator(), tmp.dir, &.{ "-j1", "--group-by=cache" }, 0);
    try expect(contains(out, "4 B"));
    _ = try run(arena.allocator(), tmp.dir, &.{ "-j1", "--group-by=cache", "--assert-max=3" }, 1);
}

test "ranking considers every linked path while the limit counts an inode once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makeDir("a");
    try tmp.dir.writeFile(.{ .sub_path = "z", .data = "abcd" });
    try tmp.dir.writeFile(.{ .sub_path = "b", .data = "abcd" });
    try std.posix.linkat(tmp.dir.fd, "z", tmp.dir.fd, "a/link", 0);
    const out = try run(arena.allocator(), tmp.dir, &.{ "-j1", "--files", "-t1", "--assert-max=8" }, 0);
    try expect(contains(out, "/a/link"));
}

test "directory budgets report every limit and fail closed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try tmp.dir.makePath("dist/app/js");
    try tmp.dir.writeFile(.{ .sub_path = "dist/app/js/main", .data = "1234" });
    try std.posix.linkat(tmp.dir.fd, "dist/app/js/main", tmp.dir.fd, "dist/link", 0);
    const args: []const []const u8 = &.{ "-j1", "--budget=config.json", "dist" };
    try tmp.dir.writeFile(.{ .sub_path = "config.json", .data = 
        \\{"app/js":"4B",".":"1MB"}
    });
    const ok = try run(alloc, tmp.dir, args, 0);
    try expect(contains(ok, "4 / 4 bytes  OK"));
    try tmp.dir.writeFile(.{ .sub_path = "config.json", .data = 
        \\{"app/js":"3B","images":"1MB"}
    });
    const fail = try run(alloc, tmp.dir, args, 1);
    try expect(contains(fail, "OVER") and contains(fail, "missing"));
    for ([_][]const u8{ "{}", "{\"..\":\"2B\"}", "{\"app\":1}", "{\"app\":\"x\"}", "{\".\":\"1\",\".\":\"2\"}" }) |data| {
        try tmp.dir.writeFile(.{ .sub_path = "config.json", .data = data });
        _ = try run(alloc, tmp.dir, args, 1);
    }
}

test "extension groups fold case, filter per file and charge links once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makeDir("dir");
    try tmp.dir.writeFile(.{ .sub_path = "dir/a.TXT", .data = "abcd" });
    try tmp.dir.writeFile(.{ .sub_path = "b.txt", .data = "12" });
    try tmp.dir.writeFile(.{ .sub_path = ".env", .data = "34" });
    try tmp.dir.writeFile(.{ .sub_path = "x.log", .data = "1" });
    try std.posix.linkat(tmp.dir.fd, "dir/a.TXT", tmp.dir.fd, "other.zip", 0);
    const out = try run(arena.allocator(), tmp.dir, &.{ "--group-by=ext", "--min=2", "--assert-max=8" }, 0);
    try expect(contains(out, "2    75.0%  .txt"));
    try expect(contains(out, "25.0%  (none)"));
    try expect(!contains(out, ".log"));
    try before(out, ".txt", "(none)");
    try before(out, "(none)", ".zip");
    const empty = try run(arena.allocator(), tmp.dir, &.{ "--group-by", "ext", "--min=5" }, 0);
    try expect(contains(empty, "No matching"));
}

test "budget preserves display filters when an ancestor matches only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makePath("app/small");
    try tmp.dir.writeFile(.{ .sub_path = "app/small/f", .data = "123" });
    try tmp.dir.writeFile(.{ .sub_path = "app/f", .data = "12345" });
    try tmp.dir.writeFile(.{ .sub_path = "limits", .data = "{\"app\":\"6\"}" });
    const out = try run(arena.allocator(), tmp.dir, &.{ "--budget=limits", "--only=app", "--min=4" }, 1);
    try expect(contains(out, "8 / 6 bytes  OVER"));
}

test "budget on a symlink uses its display name for only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makeDir("dist");
    try tmp.dir.makeDir("app");
    try tmp.dir.symLink("../app", "dist/link", .{});
    try tmp.dir.writeFile(.{ .sub_path = "app/app", .data = "123" });
    try tmp.dir.writeFile(.{ .sub_path = "app/other", .data = "12345" });
    try tmp.dir.writeFile(.{ .sub_path = "limits", .data = "{\"link\":\"3\"}" });
    const out = try run(arena.allocator(), tmp.dir, &.{ "-L", "--budget=limits", "--only=app", "dist" }, 0);
    try expect(contains(out, "3 / 3 bytes  OK"));
}

test "duplicate report verifies content and collapses aliases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try tmp.dir.makeDir("sub");
    for ([_][]const u8{ "a", "b", "sub/c" }) |path|
        try tmp.dir.writeFile(.{ .sub_path = path, .data = "abcd" });
    try tmp.dir.writeFile(.{ .sub_path = "different", .data = "abce" });
    try std.posix.linkat(tmp.dir.fd, "a", tmp.dir.fd, "hard", 0);
    try tmp.dir.symLink("a", "sym", .{});
    try tmp.dir.symLink("b", "alias", .{});
    _ = try run(alloc, tmp.dir, &.{ "--duplicates", "-L", "--assert-max=16" }, 0);
    _ = try run(alloc, tmp.dir, &.{ "--duplicates", "-L", "--assert-max=15" }, 1);
    try tmp.dir.deleteFile("alias");
    const out = try run(alloc, tmp.dir, &.{ "--duplicates", "-L", "--min=4" }, 0);
    try expect(contains(out, "3 copies  8 duplicate bytes"));
    try expect(contains(out, "Duplicate total: 8 bytes"));
    try before(out, "/a\n", "/b\n");
    try expect(!contains(out, "different") and !contains(out, "/hard") and !contains(out, "/sym"));
    const filtered = try run(alloc, tmp.dir, &.{ "--duplicates", "--exclude=sub" }, 0);
    try expect(contains(filtered, "Duplicate total: 4 bytes"));
    const empty = try run(alloc, tmp.dir, &.{ "--duplicates", "--min=5" }, 0);
    try expect(contains(empty, "Duplicate total: 0 bytes"));
    _ = try run(alloc, tmp.dir, &.{ "--duplicates", "--files" }, 1);
}

test "Git cache totals separate nested worktrees and exclude unowned caches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "outer/.git", "outer/target/.next", "outer/target/nested/node_modules", "loose/target" }) |dir|
        try tmp.dir.makePath(dir);
    try tmp.dir.writeFile(.{ .sub_path = "outer/target/nested/.git", .data = "gitdir: elsewhere" });
    try tmp.dir.writeFile(.{ .sub_path = "outer/target/.next/f", .data = "123" });
    try tmp.dir.writeFile(.{ .sub_path = "outer/target/nested/node_modules/f", .data = "12345" });
    try tmp.dir.writeFile(.{ .sub_path = "loose/target/f", .data = "unowned" });
    const out = try run(arena.allocator(), tmp.dir, &.{ "--group-by=project", "--exclude=.git", "--assert-max=8" }, 0);
    try before(out, "/outer/target/nested", "/outer\n");
    try expect(!contains(out, "loose"));
    try expect(contains(out, "5 B") and contains(out, "3 B"));
    _ = try run(arena.allocator(), tmp.dir, &.{ "--group-by", "project", "--assert-max=7", "outer" }, 1);
}

test "project cache ownership is independent of worker order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "z/.git", "z/target", "a/.git", "a/target" }) |dir| try tmp.dir.makePath(dir);
    try tmp.dir.writeFile(.{ .sub_path = "z/target/f", .data = "123" });
    try std.posix.linkat(tmp.dir.fd, "z/target/f", tmp.dir.fd, "a/target/f", 0);
    for ([_][]const u8{ "-j1", "-j4" }) |jobs| {
        const out = try run(arena.allocator(), tmp.dir, &.{ "--group-by=project", jobs }, 0);
        try expect(contains(out, "/a\n") and !contains(out, "/z\n"));
    }
}

test "project follows a linked Git marker only with -L" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.makePath("repo/target");
    try tmp.dir.makeDir("metadata");
    try tmp.dir.symLink("../metadata", "repo/.git", .{});
    try tmp.dir.writeFile(.{ .sub_path = "repo/target/out", .data = "123" });
    const skipped = try run(arena.allocator(), tmp.dir, &.{"--group-by=project"}, 0);
    try expect(contains(skipped, "No matching"));
    const followed = try run(arena.allocator(), tmp.dir, &.{ "--group-by=project", "-L" }, 0);
    try expect(contains(followed, "/repo\n"));
}
