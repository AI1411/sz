/// worker.zig - 並列スキャン用ワーカースレッド (Issue #17)
///
/// WorkerContext を共有しながら複数スレッドが同時にディレクトリをスキャンする。
/// ファイルサイズは atomic 操作で集計し、サブディレクトリはキューに追加する。
const std = @import("std");
const posix = std.posix;
const queue_mod = @import("queue.zig");
const pattern_filter = @import("pattern");
const term_safe = @import("term_safe");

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
    /// 直下ファイルの最大更新時刻 (Unix エポック秒)。0 は未取得。
    /// 子孫を含めた最大値は DirEntry へ変換するときに集計する。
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
    /// 権限エラー発生パス数 (atomic: 複数スレッドから加算)
    /// AccessDenied (EACCES) と PermissionDenied (EPERM) の両方を数える。
    perm_errors: std.atomic.Value(u32) = .{ .raw = 0 },
    /// 権限以外で読み取れなかったパス数 (atomic: 複数スレッドから加算)
    skip_errors: std.atomic.Value(u32) = .{ .raw = 0 },
    /// 警告行がワーカー間で混ざらないようにする。
    warn_mutex: std.Thread.Mutex = .{},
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

/// ディレクトリ inode ではなく、ファイルの mtime を --older 用に残す。
fn noteFileMtime(node: *ScanNode, stat: posix.Stat) void {
    const mtime = getStatMtime(stat);
    if (mtime > node.mtime) node.mtime = mtime;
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

fn isPermissionError(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => true,
        else => false,
    };
}

/// 警告に載せるパス。子エントリがあるときは親のフルパスと結合する。
/// パス中の制御文字は端末に出す前に `?` へ置換する。
fn formatAccessWarning(buf: []u8, dir_path: []const u8, child: ?[]const u8, reason: []const u8) ![]u8 {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();
    try w.writeAll("sz: warning: cannot access '");
    try term_safe.write(w, dir_path);
    if (child) |name| {
        if (!(dir_path.len > 0 and dir_path[dir_path.len - 1] == '/')) try w.writeByte('/');
        try term_safe.write(w, name);
    }
    try w.writeAll("': ");
    try w.writeAll(reason);
    try w.writeByte('\n');
    return stream.getWritten();
}

fn formatLoopWarning(buf: []u8, dir_path: []const u8, name: []const u8) ![]u8 {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();
    try w.writeAll("sz: warning: symbolic link loop detected at '");
    try term_safe.write(w, dir_path);
    if (!(dir_path.len > 0 and dir_path[dir_path.len - 1] == '/')) try w.writeByte('/');
    try term_safe.write(w, name);
    try w.writeAll("'\n");
    return stream.getWritten();
}

fn writeWarning(ctx: *WorkerContext, dir_path: []const u8, child: ?[]const u8, reason: []const u8) void {
    ctx.warn_mutex.lock();
    defer ctx.warn_mutex.unlock();

    var buf: [std.fs.max_path_bytes * 2 + 160]u8 = undefined;
    const msg = formatAccessWarning(&buf, dir_path, child, reason) catch
        "sz: warning: cannot access path\n";
    std.fs.File.stderr().writeAll(msg) catch {};
}

/// スキャンを不完全にするエラーを警告し、件数に加算する。
/// 権限エラー（AccessDenied / PermissionDenied）とその他（スキップ）を分ける。
fn recordScanError(ctx: *WorkerContext, dir_path: []const u8, child: ?[]const u8, err: anyerror) void {
    if (isPermissionError(err)) {
        writeWarning(ctx, dir_path, child, "permission denied");
        _ = ctx.perm_errors.fetchAdd(1, .monotonic);
    } else {
        writeWarning(ctx, dir_path, child, @errorName(err));
        _ = ctx.skip_errors.fetchAdd(1, .monotonic);
    }
}

fn accountFile(ctx: *WorkerContext, dir: std.fs.Dir, node: *ScanNode, name: []const u8, follow: bool) void {
    const flags: u32 = if (follow) 0 else posix.AT.SYMLINK_NOFOLLOW;
    const os_stat = posix.fstatat(dir.fd, name, flags) catch |err| {
        recordScanError(ctx, node.path, name, err);
        return;
    };
    noteFileMtime(node, os_stat);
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
        processDir(ctx, item) catch |err| {
            recordScanError(ctx, item.path, null, err);
        };
    }
}

fn processDir(ctx: *WorkerContext, item: queue_mod.WorkItem) !void {
    const node: *ScanNode = @ptrCast(@alignCast(item.context orelse return));

    var dir = std.fs.openDirAbsolute(item.path, .{
        .iterate = true,
        // リンク由来のパスは末尾がシンボリックリンクなので、辿らないと開けない。
        .no_follow = !node.via_symlink,
    }) catch |err| {
        recordScanError(ctx, item.path, null, err);
        return;
    };
    defer dir.close();

    const dir_dev = getDeviceId(dir) catch |err| {
        recordScanError(ctx, item.path, null, err);
        return;
    };
    if (!ctx.cross_mount and dir_dev != ctx.root_dev) return;

    // ディレクトリ名がパターンに一致するなら、中のファイルは全て集計する。
    const count_all_files = directorySelectsAllFiles(ctx, node);

    var iter = dir.iterate();
    while (true) {
        const entry = iter.next() catch |err| {
            recordScanError(ctx, item.path, null, err);
            break;
        } orelse break;
        var kind = entry.kind;
        if (kind == .unknown) {
            const st = dir.statFile(entry.name) catch |err| {
                recordScanError(ctx, item.path, entry.name, err);
                continue;
            };
            kind = st.kind;
        }

        switch (kind) {
            .file => {
                if (!count_all_files and !fileMatchesOnly(ctx, entry.name)) continue;
                accountFile(ctx, dir, node, entry.name, false);
            },
            .sym_link => {
                if (!ctx.follow_symlinks) continue;
                const st = dir.statFile(entry.name) catch |err| {
                    recordScanError(ctx, item.path, entry.name, err);
                    continue;
                };
                switch (st.kind) {
                    .file => {
                        if (!count_all_files and !fileMatchesOnly(ctx, entry.name)) continue;
                        accountFile(ctx, dir, node, entry.name, true);
                    },
                    .directory => {
                        // リンク先の (dev, ino)。flags=0 はシンボリックリンクを辿る。
                        const target = posix.fstatat(dir.fd, entry.name, 0) catch |err| {
                            recordScanError(ctx, item.path, entry.name, err);
                            continue;
                        };
                        if (!ctx.cross_mount and target.dev != ctx.root_dev) continue;
                        const first_visit = ctx.visited.claim(target.dev, target.ino) catch |err| {
                            recordScanError(ctx, item.path, entry.name, err);
                            continue;
                        };
                        if (!first_visit) {
                            var warn_buf: [std.fs.max_path_bytes * 2 + 80]u8 = undefined;
                            const warn_msg = formatLoopWarning(&warn_buf, item.path, entry.name) catch
                                "sz: warning: symlink loop detected\n";
                            ctx.warn_mutex.lock();
                            defer ctx.warn_mutex.unlock();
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

test "warning names the full path, not only the basename" {
    var buf: [160]u8 = undefined;
    const msg = try formatAccessWarning(&buf, "/Users/me/Library/Mail", null, "permission denied");
    try std.testing.expectEqualStrings(
        "sz: warning: cannot access '/Users/me/Library/Mail': permission denied\n",
        msg,
    );

    const child = try formatAccessWarning(&buf, "/Users/me/Library", "Mail", "NameTooLong");
    try std.testing.expectEqualStrings(
        "sz: warning: cannot access '/Users/me/Library/Mail': NameTooLong\n",
        child,
    );
}

test "warning replaces control characters in directory names" {
    var buf: [160]u8 = undefined;
    const hostile = "esc\x1b[31mRED\x1b[2Jx";
    const msg = try formatAccessWarning(&buf, "/tmp", hostile, "permission denied");
    try std.testing.expectEqualStrings(
        "sz: warning: cannot access '/tmp/esc?[31mRED?[2Jx': permission denied\n",
        msg,
    );
    try std.testing.expect(std.mem.indexOfScalar(u8, msg, 0x1b) == null);
}

fn testingContext(
    allocator: std.mem.Allocator,
    q: *queue_mod.WorkQueue,
    root_dev: posix.dev_t,
    hardlinks: *HardlinkSet,
    visited: *VisitedSet,
) WorkerContext {
    return .{
        .queue = q,
        .allocator = allocator,
        .root_dev = root_dev,
        .follow_symlinks = false,
        .cross_mount = false,
        .apparent = true,
        .hardlinks = hardlinks,
        .visited = visited,
    };
}

test "worker: PermissionDenied counts as a permission error, other errors as skips" {
    const allocator = std.testing.allocator;
    var q = queue_mod.WorkQueue.init(allocator);
    defer q.deinit();
    var hardlinks = HardlinkSet.init(allocator);
    defer hardlinks.deinit();
    var visited = VisitedSet.init(allocator);
    defer visited.deinit();
    var ctx = testingContext(allocator, &q, 0, &hardlinks, &visited);

    recordScanError(&ctx, "/Users/me/Library/Mail", null, error.PermissionDenied);
    try std.testing.expectEqual(@as(u32, 1), ctx.perm_errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), ctx.skip_errors.load(.monotonic));

    recordScanError(&ctx, "/tmp/too-deep", null, error.NameTooLong);
    try std.testing.expectEqual(@as(u32, 1), ctx.perm_errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), ctx.skip_errors.load(.monotonic));
}

test "worker: file stat failure is a skip, not a zero-size success" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const allocator = std.testing.allocator;
    var q = queue_mod.WorkQueue.init(allocator);
    defer q.deinit();
    var hardlinks = HardlinkSet.init(allocator);
    defer hardlinks.deinit();
    var visited = VisitedSet.init(allocator);
    defer visited.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath(".", &path_buf);
    const dir_path_copy = try allocator.dupe(u8, dir_path);
    defer allocator.free(dir_path_copy);

    var node = ScanNode{ .name = ".", .path = dir_path_copy };
    var ctx = testingContext(allocator, &q, 0, &hardlinks, &visited);

    accountFile(&ctx, tmp.dir, &node, "missing.txt", false);

    try std.testing.expectEqual(@as(u32, 0), node.file_count.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), node.total_size.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), ctx.skip_errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), ctx.perm_errors.load(.monotonic));
}

test "worker: non-permission open failure increments skip_errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const allocator = std.testing.allocator;
    var q = queue_mod.WorkQueue.init(allocator);
    defer q.deinit();
    var hardlinks = HardlinkSet.init(allocator);
    defer hardlinks.deinit();
    var visited = VisitedSet.init(allocator);
    defer visited.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath(".", &path_buf);
    const missing_path = try std.fs.path.join(allocator, &.{ dir_path, "missing-dir" });
    defer allocator.free(missing_path);

    var node = ScanNode{ .name = "missing-dir", .path = missing_path };
    const root_stat = try posix.fstat(tmp.dir.fd);
    var ctx = testingContext(allocator, &q, root_stat.dev, &hardlinks, &visited);

    try q.enqueue(.{ .path = missing_path, .context = &node });
    q.close();
    workerFn(&ctx);

    try std.testing.expectEqual(@as(u32, 0), ctx.perm_errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), ctx.skip_errors.load(.monotonic));
}
