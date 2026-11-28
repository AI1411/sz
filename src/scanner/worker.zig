/// worker.zig - 並列スキャン用ワーカースレッド (Issue #17)
///
/// WorkerContext を共有しながら複数スレッドが同時にディレクトリをスキャンする。
/// ファイルサイズは atomic 操作で集計し、サブディレクトリはキューに追加する。
const std = @import("std");
const posix = std.posix;
const queue_mod = @import("queue.zig");
const pattern_filter = @import("pattern");

/// 並列スキャン中に各ディレクトリの結果を蓄積するノード。
/// 複数ワーカーからアトミックに更新される。
pub const ScanNode = struct {
    name: []const u8,
    path: []const u8,
    /// ファイル合計サイズ (atomic: 複数スレッドから加算)
    total_size: std.atomic.Value(u64) = .{ .raw = 0 },
    /// ファイル数 (atomic)
    file_count: std.atomic.Value(u32) = .{ .raw = 0 },
    /// ディレクトリ数 (atomic)
    dir_count: std.atomic.Value(u32) = .{ .raw = 0 },
    /// 子ノードの一覧 (mutex で保護)
    children: std.ArrayList(*ScanNode) = .{},
    children_mutex: std.Thread.Mutex = .{},
    /// 親ノードへサイズを伝播するための残り子数カウンター
    remaining_children: std.atomic.Value(u32) = .{ .raw = 0 },
    /// 親ノードへの参照 (null = ルート)
    parent: ?*ScanNode = null,
    /// ディレクトリの最終更新時刻 (Unix エポック秒)
    mtime: i64 = 0,
    /// ディレクトリへのシンボリックリンクとして到達したノード。
    /// 開くときはリンク先を辿る（no_follow だと最後の要素がリンクのため開けない）。
    via_symlink: bool = false,

    pub fn addSize(self: *ScanNode, size: u64) void {
        _ = self.total_size.fetchAdd(size, .monotonic);
    }

    pub fn addFile(self: *ScanNode) void {
        _ = self.file_count.fetchAdd(1, .monotonic);
    }

    pub fn addDir(self: *ScanNode) void {
        _ = self.dir_count.fetchAdd(1, .monotonic);
    }

    pub fn addChild(self: *ScanNode, allocator: std.mem.Allocator, child: *ScanNode) !void {
        self.children_mutex.lock();
        defer self.children_mutex.unlock();
        try self.children.append(allocator, child);
    }
};

/// 全ワーカースレッドが共有するコンテキスト。
pub const WorkerContext = struct {
    queue: *queue_mod.WorkQueue,
    allocator: std.mem.Allocator,
    root_dev: posix.dev_t,
    follow_symlinks: bool,
    cross_mount: bool,
    /// true = ファイルサイズ(st_size)を使用、false = ディスク使用量(st_blocks × 512)
    apparent: bool = false,
    /// 空でなければ、一致したファイルだけを集計する。
    /// ディレクトリ名が一致した場合はそのディレクトリ以下を全て集計する。
    only_patterns: []const []const u8 = &.{},
    /// ハードリンクを (dev, ino) で 1 回だけサイズ計上する共有集合。
    hardlinks: *HardlinkSet,
    /// 辿ったディレクトリシンボリックリンクの (dev, ino)。ループ検出に使う。
    visited: *VisitedSet,
    /// 権限エラー発生ディレクトリ数 (atomic: 複数スレッドから加算)
    perm_errors: std.atomic.Value(u32) = .{ .raw = 0 },
};

/// このディレクトリ、またはその祖先の名前が --only に一致するか。
/// 一致していれば中のファイルは名前を問わず集計する。
fn directorySelectsAllFiles(ctx: *const WorkerContext, node: *const ScanNode) bool {
    if (ctx.only_patterns.len == 0) return true;
    var current: ?*const ScanNode = node;
    while (current) |dir_node| {
        if (pattern_filter.matchAnyIgnoreCase(ctx.only_patterns, dir_node.name)) return true;
        current = dir_node.parent;
    }
    return false;
}

fn fileMatchesOnly(ctx: *const WorkerContext, name: []const u8) bool {
    return pattern_filter.matchAnyIgnoreCase(ctx.only_patterns, name);
}

fn getDeviceId(dir: std.fs.Dir) !posix.dev_t {
    const stat = try posix.fstat(dir.fd);
    return stat.dev;
}

/// プラットフォーム非依存で posix.Stat から mtime (秒) を取得する。
fn getStatMtime(stat: posix.Stat) i64 {
    // Linux: stat.mtim (timespec フィールド名は x86_64=tv_sec / aarch64=sec)
    // macOS: stat.mtimespec.sec
    if (comptime @hasField(posix.Stat, "mtim")) {
        const mtim = stat.mtim;
        const T = @TypeOf(mtim);
        if (comptime @hasField(T, "tv_sec")) {
            return @intCast(mtim.tv_sec);
        } else if (comptime @hasField(T, "sec")) {
            return @intCast(mtim.sec);
        }
    } else if (comptime @hasField(posix.Stat, "mtimespec")) {
        return @intCast(stat.mtimespec.sec);
    }
    return 0;
}

/// dev_t は macOS で符号付き (i32)、Linux で符号なし (u64) のため、
/// 符号付きは i64 へ符号拡張してからビットを保ち、符号なしはそのまま u64 にする。
fn devToU64(dev: posix.dev_t) u64 {
    return switch (@typeInfo(posix.dev_t)) {
        .int => |info| switch (info.signedness) {
            .signed => @bitCast(@as(i64, dev)),
            .unsigned => @as(u64, dev),
        },
        else => @compileError("posix.dev_t is not an integer"),
    };
}

const InodeKey = u128;

fn inodeKey(dev: posix.dev_t, ino: posix.ino_t) InodeKey {
    const dev64: u64 = devToU64(dev);
    const ino64: u64 = @intCast(ino);
    return (@as(u128, dev64) << 64) | @as(u128, ino64);
}

fn unsignedStatInt(value: anytype) u64 {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .int => |info| switch (info.signedness) {
            .signed => if (value > 0) @intCast(value) else 0,
            .unsigned => @intCast(value),
        },
        else => @compileError("stat field is not an integer"),
    };
}

/// du と同じく、nlink > 1 の inode はスキャン全体でサイズを 1 回だけ計上する。
/// --apparent でも同じ。nlink <= 1（通常ファイルやシンボリックリンク先）は毎回計上する。
pub const HardlinkSet = struct {
    mutex: std.Thread.Mutex = .{},
    seen: std.AutoHashMap(InodeKey, void),

    pub fn init(allocator: std.mem.Allocator) HardlinkSet {
        return .{ .seen = std.AutoHashMap(InodeKey, void).init(allocator) };
    }

    pub fn deinit(self: *HardlinkSet) void {
        self.seen.deinit();
    }

    /// true ならこのエントリのサイズを加算してよい。
    pub fn claimSize(self: *HardlinkSet, dev: posix.dev_t, ino: posix.ino_t, nlink: u64) bool {
        if (nlink <= 1) return true;
        self.mutex.lock();
        defer self.mutex.unlock();
        const gop = self.seen.getOrPut(inodeKey(dev, ino)) catch return true;
        return !gop.found_existing;
    }
};

/// ディレクトリシンボリックリンクのループ検出。
/// ルートと、リンクを辿って開いたディレクトリの (dev, ino) を記録する。
/// 実ディレクトリ（リンク経由でないもの）は入れない。同じ実体へのリンクは内容を集計し、
/// 一度辿った inode へ戻るリンクだけを打ち切る。
pub const VisitedSet = struct {
    mutex: std.Thread.Mutex = .{},
    seen: std.AutoHashMap(InodeKey, void),

    pub fn init(allocator: std.mem.Allocator) VisitedSet {
        return .{ .seen = std.AutoHashMap(InodeKey, void).init(allocator) };
    }

    pub fn deinit(self: *VisitedSet) void {
        self.seen.deinit();
    }

    /// true なら未訪問なので登録した。false なら既に辿っている。
    pub fn claim(self: *VisitedSet, dev: posix.dev_t, ino: posix.ino_t) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const gop = try self.seen.getOrPut(inodeKey(dev, ino));
        return !gop.found_existing;
    }
};

fn accountFile(ctx: *WorkerContext, dir: std.fs.Dir, node: *ScanNode, name: []const u8, follow: bool) void {
    const flags: u32 = if (follow) 0 else posix.AT.SYMLINK_NOFOLLOW;
    const os_stat = posix.fstatat(dir.fd, name, flags) catch return;
    if (ctx.hardlinks.claimSize(os_stat.dev, os_stat.ino, unsignedStatInt(os_stat.nlink))) {
        const size: u64 = if (ctx.apparent)
            unsignedStatInt(os_stat.size)
        else if (os_stat.blocks > 0)
            @as(u64, @intCast(os_stat.blocks)) * 512
        else
            0;
        node.addSize(size);
    }
    node.addFile();
}

/// ワーカースレッドのエントリポイント。
/// キューからディレクトリを取り出し、ファイルサイズを集計してサブディレクトリをキューに追加する。
pub fn workerFn(ctx: *WorkerContext) void {
    while (ctx.queue.dequeue()) |item| {
        defer ctx.queue.finishWorker();
        processDir(ctx, item) catch {};
    }
}

fn processDir(ctx: *WorkerContext, item: queue_mod.WorkItem) !void {
    const node: *ScanNode = @ptrCast(@alignCast(item.context orelse return));

    var dir = std.fs.openDirAbsolute(item.path, .{
        .iterate = true,
        // リンク由来のパスは末尾がシンボリックリンクなので、辿らないと開けない。
        .no_follow = !node.via_symlink,
    }) catch |err| switch (err) {
        error.AccessDenied => {
            var warn_buf: [512]u8 = undefined;
            const name = std.fs.path.basename(item.path);
            const warn_msg = std.fmt.bufPrint(
                &warn_buf,
                "sz: warning: cannot access '{s}': permission denied\n",
                .{name},
            ) catch "sz: warning: permission denied\n";
            std.fs.File.stderr().writeAll(warn_msg) catch {};
            _ = ctx.perm_errors.fetchAdd(1, .monotonic);
            return;
        },
        else => return,
    };
    defer dir.close();

    const dir_dev = getDeviceId(dir) catch return;
    if (!ctx.cross_mount and dir_dev != ctx.root_dev) return;

    // ディレクトリ自身の mtime を取得する
    const dir_raw_stat = posix.fstat(dir.fd) catch null;
    if (dir_raw_stat) |s| {
        node.mtime = getStatMtime(s);
    }

    // ディレクトリ名がパターンに一致するなら、中のファイルは全て集計する。
    const count_all_files = directorySelectsAllFiles(ctx, node);

    var iter = dir.iterate();
    while (iter.next() catch null) |entry| {
        var kind = entry.kind;
        if (kind == .unknown) {
            const st = dir.statFile(entry.name) catch continue;
            kind = st.kind;
        }

        switch (kind) {
            .file => {
                if (!count_all_files and !fileMatchesOnly(ctx, entry.name)) continue;
                accountFile(ctx, dir, node, entry.name, false);
            },
            .sym_link => {
                if (!ctx.follow_symlinks) continue;
                const st = dir.statFile(entry.name) catch continue;
                switch (st.kind) {
                    .file => {
                        if (!count_all_files and !fileMatchesOnly(ctx, entry.name)) continue;
                        accountFile(ctx, dir, node, entry.name, true);
                    },
                    .directory => {
                        // リンク先の (dev, ino)。flags=0 はシンボリックリンクを辿る。
                        const target = posix.fstatat(dir.fd, entry.name, 0) catch continue;
                        if (!ctx.cross_mount and target.dev != ctx.root_dev) continue;
                        const first_visit = ctx.visited.claim(target.dev, target.ino) catch continue;
                        if (!first_visit) {
                            var warn_buf: [512]u8 = undefined;
                            const warn_msg = std.fmt.bufPrint(
                                &warn_buf,
                                "sz: warning: symbolic link loop detected at '{s}'\n",
                                .{entry.name},
                            ) catch "sz: warning: symlink loop detected\n";
                            std.fs.File.stderr().writeAll(warn_msg) catch {};
                            continue;
                        }

                        const child_name = try ctx.allocator.dupe(u8, entry.name);
                        const child_path = try std.fs.path.join(ctx.allocator, &.{ item.path, entry.name });
                        const child_node = try ctx.allocator.create(ScanNode);
                        child_node.* = .{
                            .name = child_name,
                            .path = child_path,
                            .parent = node,
                            .via_symlink = true,
                        };
                        try node.addChild(ctx.allocator, child_node);
                        node.addDir();
                        _ = node.remaining_children.fetchAdd(1, .monotonic);
                        try ctx.queue.enqueue(.{ .path = child_path, .context = child_node });
                    },
                    else => {},
                }
            },
            .directory => {
                const child_name = try ctx.allocator.dupe(u8, entry.name);
                const child_path = try std.fs.path.join(ctx.allocator, &.{ item.path, entry.name });
                const child_node = try ctx.allocator.create(ScanNode);
                child_node.* = .{
                    .name = child_name,
                    .path = child_path,
                    .parent = node,
                };
                try node.addChild(ctx.allocator, child_node);
                node.addDir();
                _ = node.remaining_children.fetchAdd(1, .monotonic);
                try ctx.queue.enqueue(.{ .path = child_path, .context = child_node });
            },
            else => {},
        }
    }
}

// ─── tests ───────────────────────────────────────────────────────────────────

test "worker: only_patterns skips other files and ignores extension case" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("app.log", .{});
        defer f.close();
        try f.writeAll("logdata!"); // 8 bytes
    }
    {
        const f = try tmp.dir.createFile("DEBUG.LOG", .{});
        defer f.close();
        try f.writeAll("ZZ"); // 2 bytes
    }
    {
        const f = try tmp.dir.createFile("notes.txt", .{});
        defer f.close();
        try f.writeAll("nope"); // 4 bytes, must not count
    }

    const allocator = std.testing.allocator;
    var q = queue_mod.WorkQueue.init(allocator);
    defer q.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath(".", &path_buf);
    const dir_path_copy = try allocator.dupe(u8, dir_path);
    defer allocator.free(dir_path_copy);

    var root_node = ScanNode{ .name = ".", .path = dir_path_copy };

    const root_stat = try posix.fstat(tmp.dir.fd);
    const only = [_][]const u8{"*.log"};
    var hardlinks = HardlinkSet.init(allocator);
    defer hardlinks.deinit();
    var visited = VisitedSet.init(allocator);
    defer visited.deinit();
    var ctx = WorkerContext{
        .queue = &q,
        .allocator = allocator,
        .root_dev = root_stat.dev,
        .follow_symlinks = false,
        .cross_mount = false,
        .apparent = true,
        .only_patterns = &only,
        .hardlinks = &hardlinks,
        .visited = &visited,
    };

    try q.enqueue(.{ .path = dir_path_copy, .context = &root_node });
    q.close();
    workerFn(&ctx);

    try std.testing.expectEqual(@as(u64, 10), root_node.total_size.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 2), root_node.file_count.load(.monotonic));
}

test "worker: file sizes are accumulated atomically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 3 ファイル作成
    {
        const f = try tmp.dir.createFile("a.txt", .{});
        defer f.close();
        try f.writeAll("hello"); // 5 bytes
    }
    {
        const f = try tmp.dir.createFile("b.txt", .{});
        defer f.close();
        try f.writeAll("world!"); // 6 bytes
    }

    const allocator = std.testing.allocator;
    var q = queue_mod.WorkQueue.init(allocator);
    defer q.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath(".", &path_buf);
    const dir_path_copy = try allocator.dupe(u8, dir_path);
    defer allocator.free(dir_path_copy);

    var root_node = ScanNode{ .name = ".", .path = dir_path_copy };

    const root_stat = try posix.fstat(tmp.dir.fd);
    var hardlinks = HardlinkSet.init(allocator);
    defer hardlinks.deinit();
    var visited = VisitedSet.init(allocator);
    defer visited.deinit();
    var ctx = WorkerContext{
        .queue = &q,
        .allocator = allocator,
        .root_dev = root_stat.dev,
        .follow_symlinks = false,
        .cross_mount = false,
        .apparent = true, // 正確なバイト数をテストするため apparent size を使用
        .hardlinks = &hardlinks,
        .visited = &visited,
    };

    try q.enqueue(.{ .path = dir_path_copy, .context = &root_node });
    q.close();

    // ワーカーを同期実行
    workerFn(&ctx);

    try std.testing.expectEqual(@as(u64, 11), root_node.total_size.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 2), root_node.file_count.load(.monotonic));
}

test "worker: subdirs are enqueued" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makeDir("sub1");
    try tmp.dir.makeDir("sub2");

    const allocator = std.testing.allocator;
    var q = queue_mod.WorkQueue.init(allocator);
    defer q.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath(".", &path_buf);
    const dir_path_copy = try allocator.dupe(u8, dir_path);
    defer allocator.free(dir_path_copy);

    var root_node = ScanNode{ .name = ".", .path = dir_path_copy };

    const root_stat = try posix.fstat(tmp.dir.fd);
    var hardlinks = HardlinkSet.init(allocator);
    defer hardlinks.deinit();
    var visited = VisitedSet.init(allocator);
    defer visited.deinit();
    var ctx = WorkerContext{
        .queue = &q,
        .allocator = allocator,
        .root_dev = root_stat.dev,
        .follow_symlinks = false,
        .cross_mount = false,
        .hardlinks = &hardlinks,
        .visited = &visited,
    };

    try q.enqueue(.{ .path = dir_path_copy, .context = &root_node });
    q.close();

    workerFn(&ctx);

    try std.testing.expectEqual(@as(u32, 2), root_node.dir_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 2), root_node.children.items.len);

    // 子ノードのメモリを解放 (dir_path_copy は defer で解放)
    for (root_node.children.items) |child| {
        allocator.free(child.path);
        allocator.free(child.name);
        allocator.destroy(child);
    }
    root_node.children.deinit(allocator);
}

test "getStatMtime: returns positive mtime from real directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const stat = try posix.fstat(tmp.dir.fd);
    const mtime = getStatMtime(stat);
    try std.testing.expect(mtime > 0);
}
