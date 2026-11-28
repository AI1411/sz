/// parallel.zig - 並列スキャンエンジン (Issue #18-19)
///
/// CPUコア数に応じたスレッドプールでディレクトリを並列スキャンする。
/// サイズ集計は atomic 操作を使用してスレッドセーフに行う。
/// スキャン完了後にサイズを伝播し、DirEntry ツリーを構築する。
const std = @import("std");
const posix = std.posix;
const types = @import("types");
const queue_mod = @import("queue.zig");
const worker_mod = @import("worker.zig");

pub const ScanOptions = struct {
    /// シンボリックリンクを追跡するか（デフォルト: 追跡しない）
    follow_symlinks: bool = false,
    /// マウントポイントを越えてスキャンするか（デフォルト: 越えない）
    cross_mount: bool = false,
    /// 並列ワーカー数。null = CPU コア数（自動）
    jobs: ?u32 = null,
    /// true = ファイルサイズ(st_size)を使用、false = ディスク使用量(st_blocks × 512)
    apparent: bool = false,
    /// --only / media / logs。空なら全ファイルを集計する。
    /// ファイル名は大文字小文字を区別しない。ディレクトリ名が一致したときは中身を全て集計する。
    only_patterns: []const []const u8 = &.{},
};

fn sizeDescending(_: void, a: types.DirEntry, b: types.DirEntry) bool {
    return a.total_size > b.total_size;
}

/// ScanNode ツリーをサイズ降順ソート済みの DirEntry ツリーに変換する。
/// sizes は各ノードの直接ファイルサイズのみを持つため、まず伝播が必要。
fn buildDirEntry(
    allocator: std.mem.Allocator,
    node: *worker_mod.ScanNode,
) std.mem.Allocator.Error!types.DirEntry {
    // 子ノードを再帰的に変換
    var children_list: std.ArrayList(types.DirEntry) = .{};
    {
        node.children_mutex.lock();
        const child_nodes = node.children.items;
        node.children_mutex.unlock();
        for (child_nodes) |child| {
            const child_entry = try buildDirEntry(allocator, child);
            try children_list.append(allocator, child_entry);
        }
    }

    // 子の合計サイズをこのノードに加算
    var subtotal: u64 = node.total_size.load(.monotonic);
    // 配下ファイルの最大 mtime。ディレクトリ inode の mtime は使わない。
    var content_mtime: i64 = node.mtime;
    for (children_list.items) |child| {
        subtotal += child.total_size;
        if (child.mtime > content_mtime) content_mtime = child.mtime;
    }

    // 子を total_size 降順でソート
    std.sort.block(types.DirEntry, children_list.items, {}, sizeDescending);

    // dir_count: 直接子ディレクトリ数 + 子孫の dir_count
    var total_dir_count: u32 = node.dir_count.load(.monotonic);
    var total_file_count: u32 = node.file_count.load(.monotonic);
    for (children_list.items) |child| {
        total_dir_count += child.dir_count;
        total_file_count += child.file_count;
    }

    const name_copy = try allocator.dupe(u8, node.name);
    const depth_u8: u8 = blk: {
        // depth を計算するため親チェーンを辿る
        var d: u32 = 0;
        var p: ?*worker_mod.ScanNode = node.parent;
        while (p != null) : (p = p.?.parent) {
            d += 1;
            if (d >= 255) break;
        }
        break :blk @intCast(@min(d, 255));
    };

    return types.DirEntry{
        .name = name_copy.ptr,
        .name_len = @intCast(name_copy.len),
        .total_size = subtotal,
        .file_count = total_file_count,
        .dir_count = total_dir_count,
        .children = try children_list.toOwnedSlice(allocator),
        .depth = depth_u8,
        .mtime = content_mtime,
        .dev = node.dev,
        .ino = node.ino,
    };
}

/// ScanNode ツリーを再帰的に解放する。
fn freeScanNodes(allocator: std.mem.Allocator, node: *worker_mod.ScanNode) void {
    node.children_mutex.lock();
    const children = node.children.items;
    node.children_mutex.unlock();
    for (children) |child| {
        freeScanNodes(allocator, child);
        allocator.free(child.path);
        allocator.free(child.name);
        allocator.destroy(child);
    }
    node.children.deinit(allocator);
}

/// 指定パスのディレクトリを並列スキャンする。
/// CPUコア数分のワーカースレッドを起動し、結果を DirEntry ツリーとして返す。
pub fn scan(
    allocator: std.mem.Allocator,
    path: []const u8,
    options: ScanOptions,
) !types.ScanResult {
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_path = try std.fs.cwd().realpath(path, &real_buf);

    // ルートだけ一度開く。子は親 fd から openat し、パス文字列では開き直さない。
    var root_dir = try std.fs.openDirAbsolute(real_path, .{ .iterate = true, .no_follow = true });
    var root_handed_off = false;
    defer if (!root_handed_off) root_dir.close();

    const root_stat = try posix.fstat(root_dir.fd);
    const basename = std.fs.path.basename(real_path);
    const root_name = if (basename.len == 0) "." else basename;

    // ルートScanNodeを確保 (パスと名前はallocatorで複製)
    const root_path = try allocator.dupe(u8, real_path);
    const root_name_copy = try allocator.dupe(u8, root_name);
    const root_node = try allocator.create(worker_mod.ScanNode);
    root_node.* = .{ .name = root_name_copy, .path = root_path };

    // ワーカーは並列に allocator を使うため、呼び出し側の allocator (Arena 等) を
    // ミューテックスで包む。キューも同じ allocator を共有するので同様に包む。
    var ts_allocator = std.heap.ThreadSafeAllocator{ .child_allocator = allocator };
    const shared_allocator = ts_allocator.allocator();

    // WorkQueue を初期化してルートをエンキュー
    var q = queue_mod.WorkQueue.init(shared_allocator);
    defer q.deinit();
    try q.enqueue(.{ .path = root_path, .context = root_node, .dir = root_dir });
    root_handed_off = true;

    // ハードリンクはワーカー間で 1 つの集合を共有し、inode ごとにサイズを 1 回だけ足す。
    var hardlinks = worker_mod.HardlinkSet.init(shared_allocator);
    defer hardlinks.deinit();

    // ディレクトリシンボリックリンクのループ検出。ルートへ戻るリンクを打ち切るため、
    // スキャン開始前にルートの (dev, ino) を訪問済みにする。
    var visited = worker_mod.VisitedSet.init(shared_allocator);
    defer visited.deinit();
    _ = try visited.claim(root_stat.dev, root_stat.ino);

    // ワーカーコンテキスト
    var ctx = worker_mod.WorkerContext{
        .queue = &q,
        .allocator = shared_allocator,
        .root_dev = root_stat.dev,
        .follow_symlinks = options.follow_symlinks,
        .cross_mount = options.cross_mount,
        .apparent = options.apparent,
        .only_patterns = options.only_patterns,
        .hardlinks = &hardlinks,
        .visited = &visited,
    };

    // ワーカー数を決定: --jobs 指定があればその値、なければ CPU コア数（最低1スレッド）
    const thread_count: usize = if (options.jobs) |j|
        @max(1, @as(usize, j))
    else
        @max(1, std.Thread.getCpuCount() catch 1);

    // ワーカースレッドを起動
    const threads = try allocator.alloc(std.Thread, thread_count);
    defer allocator.free(threads);
    for (threads) |*t| {
        t.* = try std.Thread.spawn(.{}, worker_mod.workerFn, .{&ctx});
    }

    // 全作業完了を待機してキューをクローズ（ワーカーが終了できるようにする）
    q.waitUntilDone();

    // 全ワーカースレッドの終了を待機
    for (threads) |t| {
        t.join();
    }

    // DirEntry ツリーを構築
    const root_entry = try buildDirEntry(allocator, root_node);
    const perm_errors = ctx.perm_errors.load(.monotonic);
    const skip_errors = ctx.skip_errors.load(.monotonic);

    // ScanNode ツリーを解放
    freeScanNodes(allocator, root_node);
    allocator.free(root_node.path);
    allocator.free(root_node.name);
    allocator.destroy(root_node);

    return types.ScanResult{
        .root = root_entry,
        .perm_errors = perm_errors,
        .skip_errors = skip_errors,
    };
}

// ─── tests ───────────────────────────────────────────────────────────────────

test "scan: recursive scan and size aggregation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("file1.txt", .{});
        defer f.close();
        try f.writeAll("hello");
    }
    {
        const f = try tmp.dir.createFile("file2.txt", .{});
        defer f.close();
        try f.writeAll("0123456789");
    }
    try tmp.dir.makeDir("subdir");
    {
        var sub = try tmp.dir.openDir("subdir", .{});
        defer sub.close();
        const f = try sub.createFile("file3.txt", .{});
        defer f.close();
        try f.writeAll("abcdefg");
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const result = try scan(arena.allocator(), path, .{ .apparent = true });
    try std.testing.expectEqual(@as(u64, 22), result.root.total_size);
    try std.testing.expectEqual(@as(u32, 3), result.root.file_count);
    try std.testing.expectEqual(@as(u32, 1), result.root.dir_count);
    try std.testing.expectEqual(@as(u8, 0), result.root.depth);
    try std.testing.expectEqual(@as(usize, 1), result.root.children.len);
    try std.testing.expectEqualStrings("subdir", result.root.children[0].nameSlice());
    try std.testing.expectEqual(@as(u8, 1), result.root.children[0].depth);
    try std.testing.expectEqual(@as(u64, 7), result.root.children[0].total_size);

    const root_st = try posix.fstat(tmp.dir.fd);
    try std.testing.expectEqual(types.devToU64(root_st.dev), result.root.dev);
    try std.testing.expectEqual(types.inoToU64(root_st.ino), result.root.ino);
    var sub_dir = try tmp.dir.openDir("subdir", .{});
    defer sub_dir.close();
    const sub_st = try posix.fstat(sub_dir.fd);
    try std.testing.expectEqual(types.inoToU64(sub_st.ino), result.root.children[0].ino);
}

test "scan: children are sorted by total_size descending" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makeDir("small");
    {
        var sub = try tmp.dir.openDir("small", .{});
        defer sub.close();
        const f = try sub.createFile("a.txt", .{});
        defer f.close();
        try f.writeAll("0123456789");
    }
    try tmp.dir.makeDir("large");
    {
        var sub = try tmp.dir.openDir("large", .{});
        defer sub.close();
        const f = try sub.createFile("b.txt", .{});
        defer f.close();
        try f.writeAll("a" ** 100);
    }
    try tmp.dir.makeDir("medium");
    {
        var sub = try tmp.dir.openDir("medium", .{});
        defer sub.close();
        const f = try sub.createFile("c.txt", .{});
        defer f.close();
        try f.writeAll("b" ** 50);
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const result = try scan(arena.allocator(), path, .{ .apparent = true });
    try std.testing.expectEqual(@as(usize, 3), result.root.children.len);
    try std.testing.expect(result.root.children[0].total_size >= result.root.children[1].total_size);
    try std.testing.expect(result.root.children[1].total_size >= result.root.children[2].total_size);
    try std.testing.expectEqual(@as(u64, 100), result.root.children[0].total_size);
    try std.testing.expectEqual(@as(u64, 50), result.root.children[1].total_size);
    try std.testing.expectEqual(@as(u64, 10), result.root.children[2].total_size);
}

test "scan: symlinks not followed by default" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("real.txt", .{});
        defer f.close();
        try f.writeAll("data");
    }
    try tmp.dir.symLink("real.txt", "link.txt", .{});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const result = try scan(arena.allocator(), path, .{ .apparent = true });
    try std.testing.expectEqual(@as(u32, 1), result.root.file_count);
    try std.testing.expectEqual(@as(u64, 4), result.root.total_size);
}

test "scan: follow_symlinks=true counts symlinked file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("real.txt", .{});
        defer f.close();
        try f.writeAll("12345");
    }
    try tmp.dir.symLink("real.txt", "link.txt", .{});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const result_no = try scan(arena.allocator(), path, .{ .follow_symlinks = false, .apparent = true });
    try std.testing.expectEqual(@as(u32, 1), result_no.root.file_count);
    try std.testing.expectEqual(@as(u64, 5), result_no.root.total_size);

    const result_yes = try scan(arena.allocator(), path, .{ .follow_symlinks = true, .apparent = true });
    try std.testing.expectEqual(@as(u32, 2), result_yes.root.file_count);
    try std.testing.expectEqual(@as(u64, 10), result_yes.root.total_size);
}

fn childByName(root: types.DirEntry, name: []const u8) ?types.DirEntry {
    for (root.children) |child| {
        if (std.mem.eql(u8, child.nameSlice(), name)) return child;
    }
    return null;
}

// Issue #77: -L はディレクトリシンボリックリンクの中も集計する。
test "scan: follow_symlinks descends into a directory symlink" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("real/sub");
    {
        var sub = try tmp.dir.openDir("real/sub", .{});
        defer sub.close();
        const f = try sub.createFile("f", .{});
        defer f.close();
        try f.writeAll("hi"); // 2 bytes
    }
    try tmp.dir.symLink("real", "linkdir", .{ .is_directory = true });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const off = try scan(arena.allocator(), path, .{ .follow_symlinks = false, .apparent = true });
    try std.testing.expectEqual(@as(u64, 2), off.root.total_size);
    try std.testing.expectEqual(@as(u32, 1), off.root.file_count);
    try std.testing.expect(childByName(off.root, "linkdir") == null);

    const on = try scan(arena.allocator(), path, .{ .follow_symlinks = true, .apparent = true, .jobs = 4 });
    // real/sub/f と、linkdir 経由の同じファイル。
    try std.testing.expectEqual(@as(u64, 4), on.root.total_size);
    try std.testing.expectEqual(@as(u32, 2), on.root.file_count);

    const linkdir = childByName(on.root, "linkdir") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 2), linkdir.total_size);
    try std.testing.expectEqual(@as(u32, 1), linkdir.file_count);
    const nested = childByName(linkdir, "sub") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 2), nested.total_size);
    try std.testing.expectEqual(@as(u32, 1), nested.file_count);
}

// Issue #77: 一度辿った inode へ戻るリンクは打ち切り、スキャンが終わらない状態にしない。
test "scan: directory symlink loop is not followed again" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("file.txt", .{});
        defer f.close();
        try f.writeAll("data"); // 4 bytes
    }
    // スキャンルート自身へのリンク。辿ると無限再帰になる。
    try tmp.dir.symLink(".", "loop", .{ .is_directory = true });

    try tmp.dir.makeDir("nest");
    {
        var nest = try tmp.dir.openDir("nest", .{});
        defer nest.close();
        const f = try nest.createFile("f", .{});
        defer f.close();
        try f.writeAll("zz"); // 2 bytes
        // nest 自身へ戻るリンク。中の again は訪問済みなので打ち切る。
        try nest.symLink(".", "again", .{ .is_directory = true });
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const result = try scan(arena.allocator(), path, .{ .follow_symlinks = true, .apparent = true, .jobs = 4 });
    // file.txt は 1 回 (loop -> . はルートなので辿らない)。
    // nest/f は実ディレクトリで 1 回、nest/again が同じ中身をもう 1 回。
    try std.testing.expectEqual(@as(u64, 4 + 2 + 2), result.root.total_size);
    try std.testing.expectEqual(@as(u32, 3), result.root.file_count);
    try std.testing.expect(childByName(result.root, "loop") == null);

    const nest = childByName(result.root, "nest") orelse return error.TestExpectedEqual;
    const again = childByName(nest, "again") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 2), again.total_size);
    try std.testing.expectEqual(@as(u32, 1), again.file_count);
    try std.testing.expect(childByName(again, "again") == null);
}

test "scan: permission denied directory is skipped" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("visible.txt", .{});
        defer f.close();
        try f.writeAll("ok");
    }
    try tmp.dir.makeDir("noaccess");
    {
        var sub = try tmp.dir.openDir("noaccess", .{});
        defer sub.close();
        const f = try sub.createFile("hidden.txt", .{});
        defer f.close();
        try f.writeAll("secret");
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath("noaccess", &path_buf);
    try std.posix.fchmodat(std.posix.AT.FDCWD, dir_path, 0o000, 0);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const root_path = try tmp.dir.realpath(".", &path_buf);
    const result = try scan(arena.allocator(), root_path, .{ .apparent = true });

    try std.posix.fchmodat(std.posix.AT.FDCWD, dir_path, 0o755, 0);

    try std.testing.expectEqual(@as(u32, 1), result.root.file_count);
    try std.testing.expectEqual(@as(u64, 2), result.root.total_size);
}

test "scan: perm_errors incremented for permission denied directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("visible.txt", .{});
        defer f.close();
        try f.writeAll("ok");
    }
    try tmp.dir.makeDir("noaccess");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath("noaccess", &path_buf);
    try std.posix.fchmodat(std.posix.AT.FDCWD, dir_path, 0o000, 0);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const root_path = try tmp.dir.realpath(".", &path_buf);
    const result = try scan(arena.allocator(), root_path, .{ .apparent = true });

    try std.posix.fchmodat(std.posix.AT.FDCWD, dir_path, 0o755, 0);

    try std.testing.expectEqual(@as(u32, 1), result.perm_errors);
}

test "scan: many dirs with shared arena and multiple workers does not corrupt memory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fanout = 40;
    var name_buf: [32]u8 = undefined;
    for (0..fanout) |i| {
        const a = try std.fmt.bufPrint(&name_buf, "d{d}", .{i});
        var sub = try tmp.dir.makeOpenPath(a, .{});
        defer sub.close();
        for (0..fanout) |j| {
            const b = try std.fmt.bufPrint(&name_buf, "e{d}", .{j});
            try sub.makeDir(b);
        }
    }

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const result = try scan(arena.allocator(), path, .{ .jobs = 8, .apparent = true });
    try std.testing.expectEqual(@as(usize, fanout), result.root.children.len);
    for (result.root.children) |child| {
        try std.testing.expectEqual(@as(usize, fanout), child.children.len);
    }
}

fn diskUsage(stat: posix.Stat) u64 {
    return if (stat.blocks > 0) @as(u64, @intCast(stat.blocks)) * 512 else 0;
}

// Issue #76: 同じ inode のハードリンクは du と同様に 1 回だけサイズへ足す。
test "scan: hard links are counted once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload_len: usize = 4096;
    {
        const f = try tmp.dir.createFile("big", .{});
        defer f.close();
        try f.writeAll("x" ** payload_len);
    }
    try posix.linkat(tmp.dir.fd, "big", tmp.dir.fd, "big_hl", 0);

    {
        const f = try tmp.dir.createFile("solo", .{});
        defer f.close();
        try f.writeAll("y" ** 100);
    }

    try tmp.dir.makeDir("dir_a");
    try tmp.dir.makeDir("dir_b");
    {
        var dir_a = try tmp.dir.openDir("dir_a", .{});
        defer dir_a.close();
        const f = try dir_a.createFile("linked", .{});
        defer f.close();
        try f.writeAll("z" ** 2048);
    }
    {
        var dir_a = try tmp.dir.openDir("dir_a", .{});
        defer dir_a.close();
        var dir_b = try tmp.dir.openDir("dir_b", .{});
        defer dir_b.close();
        try posix.linkat(dir_a.fd, "linked", dir_b.fd, "linked_hl", 0);
    }

    const big_stat = try posix.fstatat(tmp.dir.fd, "big", posix.AT.SYMLINK_NOFOLLOW);
    const solo_stat = try posix.fstatat(tmp.dir.fd, "solo", posix.AT.SYMLINK_NOFOLLOW);
    var dir_a = try tmp.dir.openDir("dir_a", .{});
    defer dir_a.close();
    const linked_stat = try posix.fstatat(dir_a.fd, "linked", posix.AT.SYMLINK_NOFOLLOW);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const apparent = try scan(arena.allocator(), path, .{ .apparent = true, .jobs = 4 });
    // big 4096 + solo 100 + linked 2048。各ハードリンクの 2 本目は足さない。
    try std.testing.expectEqual(@as(u64, 4096 + 100 + 2048), apparent.root.total_size);
    // 名前は 5 つ残る (big, big_hl, solo, linked, linked_hl)。
    try std.testing.expectEqual(@as(u32, 5), apparent.root.file_count);

    const usage = try scan(arena.allocator(), path, .{ .apparent = false, .jobs = 4 });
    const once = diskUsage(big_stat) + diskUsage(solo_stat) + diskUsage(linked_stat);
    try std.testing.expectEqual(once, usage.root.total_size);
}

test "scan: path past PATH_MAX is opened from the parent directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("visible.txt", .{});
        defer f.close();
        try f.writeAll("ok");
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = try tmp.dir.realpath(".", &path_buf);

    // ディレクトリ fd から openat するので、絶対パスが PATH_MAX を超えてもその階層を開く。
    const component = "d" ** 200;
    var logical: usize = root_path.len;
    var current: std.fs.Dir = tmp.dir;
    var extra: std.ArrayList(std.fs.Dir) = .{};
    defer {
        for (extra.items) |*d| d.close();
        extra.deinit(std.testing.allocator);
    }

    var created_overlong = false;
    var level: usize = 0;
    while (level < 64) : (level += 1) {
        current.makeDir(component) catch break;
        const child = current.openDir(component, .{}) catch break;
        try extra.append(std.testing.allocator, child);
        current = child;
        logical += 1 + component.len;
        if (logical > std.fs.max_path_bytes) {
            created_overlong = true;
            break;
        }
    }
    try std.testing.expect(created_overlong);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try scan(arena.allocator(), root_path, .{ .apparent = true, .jobs = 1 });
    try std.testing.expectEqual(@as(u32, 0), result.skip_errors);
    try std.testing.expectEqual(@as(u32, 0), result.perm_errors);
    try std.testing.expectEqual(@as(u32, 1), result.root.file_count);
    try std.testing.expectEqual(@as(u64, 2), result.root.total_size);
}
