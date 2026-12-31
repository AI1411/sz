/// parallel.zig - 並列スキャンエンジン (Issue #18-19)
///
/// 既定では min(CPU コア数, 8) のスレッドプールでディレクトリを並列スキャンする。
/// サイズ集計は atomic 操作を使用してスレッドセーフに行う。
/// スキャン完了後にサイズを伝播し、DirEntry ツリーを構築する。
const std = @import("std");
const posix = std.posix;
const types = @import("types");
const queue_mod = @import("queue.zig");
const worker_mod = @import("worker.zig");
const jobs_limit = @import("jobs");
const error_text = @import("error_text");

pub const ScanOptions = struct {
    /// Subtree rescans match --only against the original entry, including link names.
    root_name: ?[]const u8 = null,
    /// シンボリックリンクを追跡するか（デフォルト: 追跡しない）
    follow_symlinks: bool = false,
    /// マウントポイントを越えてスキャンするか（デフォルト: 越えない）
    cross_mount: bool = false,
    /// 並列ワーカー数。null = min(CPU コア数, jobs_limit.default_jobs_limit)。
    /// 指定値は 1 以上、min(CPU 数 * 4, jobs_limit.max_jobs) 以下に収める。
    jobs: ?u32 = null,
    /// true = ファイルサイズ(st_size)を使用、false = ディスク使用量(st_blocks × 512)
    apparent: bool = false,
    /// --only / media / logs。空なら全ファイルを集計する。
    /// ファイル名は大文字小文字を区別しない。ディレクトリ名が一致したときは中身を全て集計する。
    only_patterns: []const []const u8 = &.{},
    projects: bool = false,
    stable_hardlinks: bool = false,
    cache_names: []const []const u8 = &.{},
    file_report: ?*@import("ranking.zig").FileReport = null,
    /// --exclude / --preset dev。一致したディレクトリは走査しない。
    /// そのサイズ・件数・配下ファイルの更新時刻は合計に含めない。
    exclude_patterns: []const []const u8 = &.{},
};

fn sizeDescending(_: void, a: types.DirEntry, b: types.DirEntry) bool {
    return a.total_size > b.total_size;
}

/// ScanNode ツリーをサイズ降順ソート済みの DirEntry ツリーに変換する。
/// sizes は各ノードの直接ファイルサイズのみを持つため、子の分はここで足す。
/// `depth` はルートを 0 とする。親チェーンは辿らない。
fn buildDirEntry(
    allocator: std.mem.Allocator,
    node: *worker_mod.ScanNode,
    depth: u32,
) std.mem.Allocator.Error!types.DirEntry {
    const child_depth: u32 = if (depth >= 255) 255 else depth + 1;
    var children_list: std.ArrayList(types.DirEntry) = .{};
    for (node.children.items) |child| {
        const child_entry = try buildDirEntry(allocator, child, child_depth);
        try children_list.append(allocator, child_entry);
    }

    // 子の合計サイズをこのノードに加算
    var subtotal: u64 = node.total_size;
    // 配下ファイルの最大 mtime。ディレクトリ inode の mtime は使わない。
    var content_mtime: i64 = node.mtime;
    for (children_list.items) |child| {
        subtotal += child.total_size;
        if (child.mtime > content_mtime) content_mtime = child.mtime;
    }

    // 子を total_size 降順でソート
    std.sort.block(types.DirEntry, children_list.items, {}, sizeDescending);

    // dir_count: 直接子ディレクトリ数 + 子孫の dir_count
    var total_dir_count: u32 = node.dir_count;
    var total_file_count: u32 = node.file_count;
    for (children_list.items) |child| {
        total_dir_count += child.dir_count;
        total_file_count += child.file_count;
    }

    const name_copy = try allocator.dupe(u8, node.name);

    return types.DirEntry{
        .name = name_copy.ptr,
        .name_len = @intCast(name_copy.len),
        .total_size = subtotal,
        .file_count = total_file_count,
        .dir_count = total_dir_count,
        .children = try children_list.toOwnedSlice(allocator),
        .depth = @intCast(@min(depth, 255)),
        .mtime = content_mtime,
        .dev = node.dev,
        .ino = node.ino,
        .git_root = node.git_root,
    };
}

const SpawnWorkerFn = *const fn (*worker_mod.WorkerContext) std.Thread.SpawnError!std.Thread;

fn spawnScanWorker(ctx: *worker_mod.WorkerContext) std.Thread.SpawnError!std.Thread {
    return std.Thread.spawn(.{}, worker_mod.workerFn, .{ctx});
}

fn closeWorkDir(dir: std.fs.Dir) void {
    var owned = dir;
    owned.close();
}

/// 起動済みワーカーを止めて join する。
/// close してから join するので、dequeue で待っているスレッドが戻ったあとで
/// 呼び出し元のスタック（ctx とキュー）を破棄できる。
fn stopStartedWorkers(queue: *queue_mod.WorkQueue, started: []const std.Thread) void {
    queue.close();
    for (started) |t| t.join();
    while (queue.dequeue()) |item| {
        if (item.dir) |dir| closeWorkDir(dir);
        queue.finishWorker();
    }
}

fn startWorkers(
    threads: []std.Thread,
    queue: *queue_mod.WorkQueue,
    ctx: *worker_mod.WorkerContext,
    spawn_fn: SpawnWorkerFn,
) std.Thread.SpawnError!usize {
    var started: usize = 0;
    errdefer stopStartedWorkers(queue, threads[0..started]);
    for (threads) |*slot| {
        slot.* = spawn_fn(ctx) catch |err| return err;
        started += 1;
    }
    return started;
}

/// 指定パスのディレクトリを並列スキャンする。
/// 既定では min(CPU コア数, 8) のワーカーを起動し、結果を DirEntry ツリーとして返す。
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
    const basename = options.root_name orelse std.fs.path.basename(real_path);
    const root_name = if (basename.len == 0) "." else basename;

    // 結果の DirEntry だけを呼び出し側のアロケータに書く。
    // ノード、フルパス、キュー、inode 集合はスキャン用アリーナに置き、
    // この関数が返る前に捨てる。呼び出し側が ArenaAllocator でも残らない。
    var scan_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scan_arena.deinit();
    var ts_allocator = std.heap.ThreadSafeAllocator{ .child_allocator = scan_arena.allocator() };
    const scan_allocator = ts_allocator.allocator();

    const root_path = try scan_allocator.dupe(u8, real_path);
    const root_name_copy = try scan_allocator.dupe(u8, root_name);
    const root_node = try scan_allocator.create(worker_mod.ScanNode);
    root_node.* = .{ .name = root_name_copy, .path = root_path };

    // ディレクトリノードはワーカーごとのアリーナに置き、全確保を直列化しない。
    // キューと inode 集合はスキャン用アリーナを mutex 経由で共有する。

    // WorkQueue を初期化してルートをエンキュー
    var q = queue_mod.WorkQueue.init(scan_allocator);
    defer q.deinit();
    defer {
        q.close();
        while (q.dequeue()) |item| {
            if (item.dir) |dir| closeWorkDir(dir);
            q.finishWorker();
        }
    }
    try q.enqueue(.{ .path = root_path, .context = root_node, .dir = root_dir });
    root_handed_off = true;

    // ハードリンクはワーカー間で 1 つの集合を共有し、inode ごとにサイズを 1 回だけ足す。
    var hardlinks = worker_mod.HardlinkSet.init(scan_allocator);
    defer hardlinks.deinit();

    // ディレクトリシンボリックリンクのループ検出。ルートへ戻るリンクを打ち切るため、
    // スキャン開始前にルートの (dev, ino) を訪問済みにする。
    var visited = worker_mod.VisitedSet.init(scan_allocator);
    defer visited.deinit();
    _ = try visited.claim(root_stat.dev, root_stat.ino);

    // ワーカーコンテキスト
    var ctx = worker_mod.WorkerContext{
        .queue = &q,
        .allocator = scan_allocator,
        .root_dev = root_stat.dev,
        .follow_symlinks = options.follow_symlinks,
        .cross_mount = options.cross_mount,
        .apparent = options.apparent,
        .only_patterns = options.only_patterns,
        .file_report = options.file_report,
        .projects = options.projects,
        .stable_hardlinks = options.projects or options.stable_hardlinks,
        .cache_names = options.cache_names,
        .exclude_patterns = options.exclude_patterns,
        .hardlinks = &hardlinks,
        .visited = &visited,
    };

    // ワーカー数: 未指定なら min(CPU コア数, 8)。指定値は上限でクランプする。
    const thread_count = jobs_limit.resolveThreadCount(options.jobs);

    const arenas = try scan_allocator.alloc(std.heap.ArenaAllocator, thread_count);
    const thread_allocs = try scan_allocator.alloc(std.mem.Allocator, thread_count);
    for (arenas, thread_allocs) |*arena, *slot| {
        arena.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        slot.* = arena.allocator();
    }
    defer for (arenas) |*arena| arena.deinit();
    ctx.thread_allocators = thread_allocs;

    const threads = try scan_allocator.alloc(std.Thread, thread_count);
    const started = startWorkers(threads, &q, &ctx, spawnScanWorker) catch |err| {
        // startWorkers が起動済みスレッドを join する。ノードはアリーナの defer が捨てる。
        // 呼び出し側は WorkerStartFailed を二重に表示しない。
        std.debug.print("sz: failed to start worker threads: {s}\n", .{error_text.describe(err)});
        return error.WorkerStartFailed;
    };

    // 全作業完了を待機してキューをクローズ（ワーカーが終了できるようにする）
    q.waitUntilDone();

    for (threads[0..started]) |t| {
        t.join();
    }

    // DirEntry ツリーを結果用アロケータへ写す。スキャン用アリーナは defer で捨てる。
    if (ctx.stable_hardlinks) hardlinks.chargeOwners();
    const root_entry = try buildDirEntry(allocator, root_node, 0);
    const perm_errors = ctx.perm_errors.load(.monotonic);
    const skip_errors = ctx.skip_errors.load(.monotonic);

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

/// root は mode 000 でもディレクトリを読める。権限拒否の検証にはならない。
fn runningAsRoot() bool {
    if (comptime @import("builtin").os.tag == .windows) return false;
    return std.posix.geteuid() == 0;
}

test "scan: permission denied directory is skipped" {
    if (runningAsRoot()) return error.SkipZigTest;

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
    defer std.posix.fchmodat(std.posix.AT.FDCWD, dir_path, 0o755, 0) catch {};

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const root_path = try tmp.dir.realpath(".", &path_buf);
    const result = try scan(arena.allocator(), root_path, .{ .apparent = true });

    try std.testing.expectEqual(@as(u32, 1), result.root.file_count);
    try std.testing.expectEqual(@as(u64, 2), result.root.total_size);
}

test "scan: perm_errors incremented for permission denied directory" {
    if (runningAsRoot()) return error.SkipZigTest;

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
    defer std.posix.fchmodat(std.posix.AT.FDCWD, dir_path, 0o755, 0) catch {};

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const root_path = try tmp.dir.realpath(".", &path_buf);
    const result = try scan(arena.allocator(), root_path, .{ .apparent = true });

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

test "clampJobs bounds an explicit worker count" {
    try std.testing.expectEqual(@as(u32, 1), jobs_limit.clampJobs(0));
    try std.testing.expectEqual(@as(u32, 1), jobs_limit.clampJobs(1));
    try std.testing.expect(jobs_limit.jobsCap() >= 4);
    try std.testing.expect(jobs_limit.jobsCap() <= jobs_limit.max_jobs);
    try std.testing.expectEqual(jobs_limit.jobsCap(), jobs_limit.clampJobs(200000));
    try std.testing.expectEqual(jobs_limit.clampJobs(4), @min(@as(u32, 4), jobs_limit.jobsCap()));
    const auto = jobs_limit.resolveThreadCount(null);
    try std.testing.expect(auto >= 1);
    try std.testing.expect(auto <= jobs_limit.default_jobs_limit);
    try std.testing.expectEqual(@as(u32, 1), jobs_limit.defaultThreadCount(0));
    try std.testing.expectEqual(@as(u32, 1), jobs_limit.defaultThreadCount(1));
    try std.testing.expectEqual(@as(u32, 8), jobs_limit.defaultThreadCount(8));
    try std.testing.expectEqual(@as(u32, 8), jobs_limit.defaultThreadCount(16));
    try std.testing.expectEqual(@as(u32, 8), jobs_limit.defaultThreadCount(64));
    // 明示の -j は既定の 8 より大きくできる（ハードキャップまで）。
    if (jobs_limit.jobsCap() > jobs_limit.default_jobs_limit) {
        const above = jobs_limit.default_jobs_limit + 1;
        try std.testing.expectEqual(@as(usize, above), jobs_limit.resolveThreadCount(above));
    }
    try std.testing.expectEqual(@as(usize, jobs_limit.clampJobs(200000)), jobs_limit.resolveThreadCount(200000));
}

test "scan: jobs far above the cap still completes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile("file.txt", .{});
        defer f.close();
        try f.writeAll("hello");
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const capped = try scan(arena.allocator(), path, .{ .apparent = true, .jobs = 200000 });
    try std.testing.expectEqual(@as(u64, 5), capped.root.total_size);
    try std.testing.expectEqual(@as(u32, 1), capped.root.file_count);

    const one = try scan(arena.allocator(), path, .{ .apparent = true, .jobs = 1 });
    try std.testing.expectEqual(one.root.total_size, capped.root.total_size);
    try std.testing.expectEqual(one.root.file_count, capped.root.file_count);
}

/// テスト用。途中で SystemResources を返し、起動したスレッドはキューが close されるまで待つ。
const fail_spawn = struct {
    var budget: std.atomic.Value(u32) = .{ .raw = 0 };
    var entered: std.atomic.Value(u32) = .{ .raw = 0 };
    var live: std.atomic.Value(u32) = .{ .raw = 0 };

    fn worker(ctx: *worker_mod.WorkerContext) void {
        _ = entered.fetchAdd(1, .acq_rel);
        _ = live.fetchAdd(1, .acq_rel);
        defer _ = live.fetchSub(1, .acq_rel);
        while (ctx.queue.dequeue()) |_| {
            ctx.queue.finishWorker();
        }
    }

    fn spawn(ctx: *worker_mod.WorkerContext) std.Thread.SpawnError!std.Thread {
        if (budget.load(.monotonic) == 0) return error.SystemResources;
        _ = budget.fetchSub(1, .monotonic);
        const before = entered.load(.acquire);
        const thread = try std.Thread.spawn(.{}, worker, .{ctx});
        while (entered.load(.acquire) == before) {
            std.Thread.sleep(std.time.ns_per_ms);
        }
        return thread;
    }
};

fn testWorkerContext(queue: *queue_mod.WorkQueue, hardlinks: *worker_mod.HardlinkSet, visited: *worker_mod.VisitedSet) worker_mod.WorkerContext {
    return .{
        .queue = queue,
        .allocator = std.testing.allocator,
        .root_dev = 0,
        .follow_symlinks = false,
        .cross_mount = false,
        .hardlinks = hardlinks,
        .visited = visited,
    };
}

test "spawn failure joins workers already started" {
    var hardlinks = worker_mod.HardlinkSet.init(std.testing.allocator);
    defer hardlinks.deinit();
    var visited = worker_mod.VisitedSet.init(std.testing.allocator);
    defer visited.deinit();

    {
        fail_spawn.budget.store(0, .monotonic);
        var q = queue_mod.WorkQueue.init(std.testing.allocator);
        defer q.deinit();
        var ctx = testWorkerContext(&q, &hardlinks, &visited);
        var threads: [1]std.Thread = undefined;
        try std.testing.expectError(error.SystemResources, startWorkers(threads[0..], &q, &ctx, fail_spawn.spawn));
    }

    fail_spawn.budget.store(2, .monotonic);
    fail_spawn.entered.store(0, .monotonic);
    fail_spawn.live.store(0, .monotonic);

    var q = queue_mod.WorkQueue.init(std.testing.allocator);
    defer q.deinit();
    var ctx = testWorkerContext(&q, &hardlinks, &visited);
    var threads: [4]std.Thread = undefined;
    errdefer if (fail_spawn.live.load(.acquire) != 0) {
        q.close();
        for (threads[0..2]) |t| t.join();
    };

    try std.testing.expectError(error.SystemResources, startWorkers(threads[0..], &q, &ctx, fail_spawn.spawn));
    try std.testing.expectEqual(@as(u32, 2), fail_spawn.entered.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), fail_spawn.live.load(.acquire));
}

// Issue #91: --exclude に一致するディレクトリは開かない。
// 除外しなければ node_modules/noaccess で perm_errors が立つ。
test "scan: exclude_patterns does not walk matching directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("keep.txt", .{});
        defer f.close();
        try f.writeAll("KEEP"); // 4
    }
    {
        const f = try tmp.dir.createFile("app.log", .{});
        defer f.close();
        try f.writeAll("logdata!"); // 8。ファイル名は除外しない
    }
    try tmp.dir.makePath("foo.log");
    {
        var dir = try tmp.dir.openDir("foo.log", .{});
        defer dir.close();
        const f = try dir.createFile("data", .{});
        defer f.close();
        try f.writeAll("DIRDATA!"); // 8。ディレクトリ名は除外する
    }
    try tmp.dir.makePath("cache");
    {
        var dir = try tmp.dir.openDir("cache", .{});
        defer dir.close();
        const f = try dir.createFile("blob", .{});
        defer f.close();
        try f.writeAll("12"); // 2。cache-* には一致しない
    }
    try tmp.dir.makePath("cache-old");
    {
        var dir = try tmp.dir.openDir("cache-old", .{});
        defer dir.close();
        const f = try dir.createFile("blob", .{});
        defer f.close();
        try f.writeAll("abcdef"); // 6
    }
    try tmp.dir.makePath("src/vendor/node_modules/noaccess");
    try tmp.dir.makePath("src/vendor/node_modules_keep");
    {
        var src = try tmp.dir.openDir("src", .{});
        defer src.close();
        const f = try src.createFile("main.zig", .{});
        defer f.close();
        try f.writeAll("code"); // 4
    }
    {
        var vendor = try tmp.dir.openDir("src/vendor", .{});
        defer vendor.close();
        const f = try vendor.createFile("lib.zig", .{});
        defer f.close();
        try f.writeAll("zz"); // 2
    }
    {
        var nm = try tmp.dir.openDir("src/vendor/node_modules", .{});
        defer nm.close();
        const f = try nm.createFile("index.js", .{});
        defer f.close();
        try f.writeAll("x" ** 100);
    }
    {
        var denied_dir = try tmp.dir.openDir("src/vendor/node_modules/noaccess", .{});
        defer denied_dir.close();
        const f = try denied_dir.createFile("hidden.txt", .{});
        defer f.close();
        try f.writeAll("secret!!");
    }
    {
        var keep = try tmp.dir.openDir("src/vendor/node_modules_keep", .{});
        defer keep.close();
        const f = try keep.createFile("ok.txt", .{});
        defer f.close();
        try f.writeAll("YES"); // 3
    }

    var denied_buf: [std.fs.max_path_bytes]u8 = undefined;
    const denied_path = try tmp.dir.realpath("src/vendor/node_modules/noaccess", &denied_buf);
    // 権限拒否の確認だけ root では成立しない。除外の検証は続行する。
    if (!runningAsRoot()) {
        try posix.fchmodat(posix.AT.FDCWD, denied_path, 0o000, 0);
        defer posix.fchmodat(posix.AT.FDCWD, denied_path, 0o755, 0) catch {};

        var denied_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer denied_arena.deinit();
        var denied_root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const denied_root = try tmp.dir.realpath(".", &denied_root_buf);
        const walked = try scan(denied_arena.allocator(), denied_root, .{ .apparent = true, .jobs = 4 });
        try std.testing.expectEqual(@as(u32, 1), walked.perm_errors);
        try std.testing.expectEqual(@as(u64, 137), walked.root.total_size);
        const walked_src = childByName(walked.root, "src") orelse return error.TestExpectedEqual;
        const walked_vendor = childByName(walked_src, "vendor") orelse return error.TestExpectedEqual;
        try std.testing.expect(childByName(walked_vendor, "node_modules") != null);
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &path_buf);

    const exclude = [_][]const u8{ "node_modules", "cache-*", "*.log" };
    const result = try scan(arena.allocator(), path, .{
        .apparent = true,
        .jobs = 4,
        .exclude_patterns = &exclude,
    });
    try std.testing.expectEqual(@as(u32, 0), result.perm_errors);
    try std.testing.expectEqual(@as(u32, 0), result.skip_errors);
    // keep 4 + app.log 8 + cache 2 + main.zig 4 + lib.zig 2 + ok.txt 3。
    try std.testing.expectEqual(@as(u64, 23), result.root.total_size);
    try std.testing.expectEqual(@as(u32, 6), result.root.file_count);
    try std.testing.expectEqual(@as(u32, 4), result.root.dir_count);
    try std.testing.expect(childByName(result.root, "foo.log") == null);
    try std.testing.expect(childByName(result.root, "cache-old") == null);
    const cache = childByName(result.root, "cache") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 2), cache.total_size);
    const src = childByName(result.root, "src") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 9), src.total_size);
    const vendor = childByName(src, "vendor") orelse return error.TestExpectedEqual;
    try std.testing.expect(childByName(vendor, "node_modules") == null);
    const kept = childByName(vendor, "node_modules_keep") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 3), kept.total_size);
}

test "scan: exclude_patterns does not follow a matching directory symlink" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("real");
    {
        var real = try tmp.dir.openDir("real", .{});
        defer real.close();
        const f = try real.createFile("file", .{});
        defer f.close();
        try f.writeAll("hello!"); // 6
    }
    try tmp.dir.makePath("rootscan");
    {
        var root = try tmp.dir.openDir("rootscan", .{});
        defer root.close();
        const f = try root.createFile("keep.txt", .{});
        defer f.close();
        try f.writeAll("ab"); // 2
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real_path = try tmp.dir.realpath("real", &real_buf);
        try root.symLink(real_path, "linkdir", .{ .is_directory = true });
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("rootscan", &path_buf);
    const exclude = [_][]const u8{"linkdir"};
    const result = try scan(arena.allocator(), path, .{
        .apparent = true,
        .jobs = 2,
        .follow_symlinks = true,
        .exclude_patterns = &exclude,
    });
    try std.testing.expectEqual(@as(u64, 2), result.root.total_size);
    try std.testing.expectEqual(@as(u32, 1), result.root.file_count);
    try std.testing.expectEqual(@as(u32, 0), result.root.dir_count);
    try std.testing.expect(childByName(result.root, "linkdir") == null);
    try std.testing.expectEqual(@as(u32, 0), result.skip_errors);
}

test "scan: exclude_patterns does not skip the root directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("node_modules");
    {
        var nm = try tmp.dir.openDir("node_modules", .{});
        defer nm.close();
        const f = try nm.createFile("pkg.js", .{});
        defer f.close();
        try f.writeAll("abc"); // 3
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("node_modules", &path_buf);
    const exclude = [_][]const u8{"node_modules"};
    const result = try scan(arena.allocator(), path, .{
        .apparent = true,
        .exclude_patterns = &exclude,
    });
    try std.testing.expectEqual(@as(u64, 3), result.root.total_size);
    try std.testing.expectEqual(@as(u32, 1), result.root.file_count);
    try std.testing.expectEqual(@as(usize, 0), result.root.children.len);
}
