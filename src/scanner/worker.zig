/// worker.zig - 並列スキャン用ワーカースレッド (Issue #17)
///
/// WorkerContext を共有しながら複数スレッドが同時にディレクトリをスキャンする。
/// 1 つの ScanNode を処理するワーカーは 1 つだけなので、集計に atomic も mutex も使わない。
/// 直下のファイルサイズはそのワーカーが足し、サブディレクトリはキューに追加する。
const std = @import("std");
const posix = std.posix;
const queue_mod = @import("queue.zig");
const pattern_filter = @import("pattern");
const term_safe = @import("term_safe");
const error_text = @import("error_text");

/// 並列スキャン中に各ディレクトリの結果を蓄積するノード。
/// キューからこのノードを取り出したワーカーだけがフィールドを書く。
/// 子の追加も、親を処理しているそのワーカーだけが行う。
/// ワーカーを join したあとで DirEntry へ変換する。
pub const ScanNode = struct {
    name: []const u8,
    /// 警告と、子ディレクトリのパス連結に使う。
    /// DirEntry には名前だけを写す。文字列はスキャン用アリーナが持ち、scan が返る前に捨てる。
    path: []const u8,
    /// 直下のファイル合計サイズ。子ディレクトリの分は変換時に足す。
    total_size: u64 = 0,
    file_count: u32 = 0,
    dir_count: u32 = 0,
    children: std.ArrayList(*ScanNode) = .{},
    /// 親ノードへの参照 (null = ルート)
    parent: ?*ScanNode = null,
    /// 直下ファイルの最大更新時刻 (Unix エポック秒)。0 は未取得。
    /// 子孫を含めた最大値は DirEntry へ変換するときに集計する。
    mtime: i64 = 0,
    /// この fd の dev / ino。パスを開き直さずに残す。
    dev: u64 = 0,
    ino: u64 = 0,
    git_root: bool = false,

    pub fn addSize(self: *ScanNode, size: u64) void {
        self.total_size +%= size;
    }

    pub fn addFile(self: *ScanNode) void {
        self.file_count +%= 1;
    }

    pub fn addDir(self: *ScanNode) void {
        self.dir_count +%= 1;
    }

    pub fn addChild(self: *ScanNode, allocator: std.mem.Allocator, child: *ScanNode) !void {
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
    projects: bool = false,
    stable_hardlinks: bool = false,
    cache_names: []const []const u8 = &.{},
    file_report: ?*@import("ranking.zig").FileReport = null,
    /// --exclude / --preset dev。一致したディレクトリは開かずキューに載せない。
    /// サイズ・件数・配下ファイルの更新時刻は親の合計に含めない。ファイル名は対象外。
    exclude_patterns: []const []const u8 = &.{},
    /// ハードリンクを (dev, ino) で 1 回だけサイズ計上する共有集合。
    hardlinks: *HardlinkSet,
    /// 辿ったディレクトリシンボリックリンクの (dev, ino)。ループ検出に使う。
    visited: *VisitedSet,
    /// ワーカーごとのアリーナ。空なら `allocator` を使う（単体テスト）。
    thread_allocators: []const std.mem.Allocator = &.{},
    allocator_claim: std.atomic.Value(usize) = .{ .raw = 0 },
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

// キャッシュ外のリンクが先に inode を取得しないよう、集計対象を走査時に絞る。
fn inCache(names: []const []const u8, node: *const ScanNode, projects: bool) bool {
    var found_cache = false;
    var current: ?*const ScanNode = node;
    while (current) |dir| : (current = dir.parent) {
        if (projects and dir.git_root) return found_cache;
        for (names) |name| {
            if (std.mem.eql(u8, name, dir.name)) found_cache = true;
        }
        if (found_cache and !projects) return true;
    }
    return false;
}

const FileSelection = enum {
    skip,
    all,
    matching,

    fn forDirectory(ctx: *const WorkerContext, node: *const ScanNode) FileSelection {
        if (ctx.cache_names.len != 0 and !inCache(ctx.cache_names, node, ctx.projects)) return .skip;
        return if (directorySelectsAllFiles(ctx, node)) .all else .matching;
    }
};

/// --exclude はディレクトリと --files の順位候補に適用する。
/// filterTree と同じく大文字小文字を区別する。
fn nameExcluded(ctx: *const WorkerContext, name: []const u8) bool {
    return ctx.exclude_patterns.len > 0 and pattern_filter.matchAny(ctx.exclude_patterns, name);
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

fn inoToU64(ino: posix.ino_t) u64 {
    return switch (@typeInfo(posix.ino_t)) {
        .int => |info| switch (info.signedness) {
            .signed => @bitCast(@as(i64, ino)),
            .unsigned => @intCast(ino),
        },
        else => @compileError("posix.ino_t is not an integer"),
    };
}

fn inodeKey(dev: posix.dev_t, ino: posix.ino_t) InodeKey {
    const dev64: u64 = devToU64(dev);
    const ino64: u64 = inoToU64(ino);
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
    owners: std.AutoHashMapUnmanaged(InodeKey, Owner) = .{},
    const Owner = struct { node: *ScanNode, size: u64 };

    fn recordOwner(self: *HardlinkSet, key: InodeKey, node: *ScanNode, size: u64) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const owner = try self.owners.getOrPut(self.seen.allocator, key);
        if (!owner.found_existing or std.mem.lessThan(u8, node.path, owner.value_ptr.node.path)) {
            owner.value_ptr.* = .{ .node = node, .size = size };
        }
    }

    // Only the scanning worker can change a node until all workers join.
    pub fn chargeOwners(self: *HardlinkSet) void {
        var iter = self.owners.valueIterator();
        while (iter.next()) |owner| owner.node.addSize(owner.size);
    }

    pub fn init(allocator: std.mem.Allocator) HardlinkSet {
        return .{ .seen = std.AutoHashMap(InodeKey, void).init(allocator) };
    }

    pub fn deinit(self: *HardlinkSet) void {
        self.owners.deinit(self.seen.allocator);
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
        writeWarning(ctx, dir_path, child, error_text.describe(err));
        _ = ctx.skip_errors.fetchAdd(1, .monotonic);
    }
}

fn accountFile(selection: FileSelection, ctx: *WorkerContext, dir: std.fs.Dir, node: *ScanNode, name: []const u8, follow: bool) void {
    switch (selection) {
        .skip => return,
        .matching => if (!pattern_filter.matchAnyIgnoreCase(ctx.only_patterns, name)) return,
        .all => {},
    }
    const flags: u32 = if (follow) 0 else posix.AT.SYMLINK_NOFOLLOW;
    const os_stat = posix.fstatat(dir.fd, name, flags) catch |err| {
        recordScanError(ctx, node.path, name, err);
        return;
    };
    const size: u64 = if (ctx.apparent)
        unsignedStatInt(os_stat.size)
    else if (os_stat.blocks > 0)
        @as(u64, @intCast(os_stat.blocks)) * 512
    else
        0;
    if (ctx.file_report) |report| {
        if (report.target == .duplicates and !ctx.cross_mount and os_stat.dev != ctx.root_dev) return;
        if (nameExcluded(ctx, name) or !report.matches(size, getStatMtime(os_stat))) return;
        // 順位はパス単位、容量の合計は inode 単位で判定する。
        const collected = switch (report.target) {
            .files => |ranking| ranking.consider(node.path, name, size),
            .duplicates => |candidates| candidates.add(node.path, name, inodeKey(os_stat.dev, os_stat.ino), os_stat, size),
            .ext => |groups| groups.add(name, size, if (os_stat.nlink > 1) inodeKey(os_stat.dev, os_stat.ino) else null),
        };
        collected catch |err| recordScanError(ctx, node.path, name, err);
    }
    noteFileMtime(node, os_stat);
    if (ctx.stable_hardlinks and os_stat.nlink > 1) {
        ctx.hardlinks.recordOwner(inodeKey(os_stat.dev, os_stat.ino), node, size) catch |err|
            recordScanError(ctx, node.path, name, err);
    } else if (ctx.hardlinks.claimSize(os_stat.dev, os_stat.ino, unsignedStatInt(os_stat.nlink))) {
        node.addSize(size);
    }
    node.addFile();
}

fn workerAllocator(ctx: *WorkerContext) std.mem.Allocator {
    if (ctx.thread_allocators.len == 0) return ctx.allocator;
    const i = ctx.allocator_claim.fetchAdd(1, .monotonic);
    return ctx.thread_allocators[i];
}

/// ワーカースレッドのエントリポイント。
/// キューからディレクトリを取り出し、ファイルサイズを集計してサブディレクトリをキューに追加する。
pub fn workerFn(ctx: *WorkerContext) void {
    const allocator = workerAllocator(ctx);
    while (ctx.queue.dequeue()) |item| {
        defer ctx.queue.finishWorker();
        processDir(ctx, allocator, item) catch |err| {
            recordScanError(ctx, item.path, null, err);
        };
    }
}

fn closeOwned(dir: std.fs.Dir) void {
    var owned = dir;
    owned.close();
}

const enqueue_batch_len = 32;

const DirBatch = struct {
    items: [enqueue_batch_len]queue_mod.WorkItem = undefined,
    len: usize = 0,

    fn push(self: *DirBatch, queue: *queue_mod.WorkQueue, item: queue_mod.WorkItem) !void {
        self.items[self.len] = item;
        self.len += 1;
        if (self.len == self.items.len) try self.flush(queue);
    }

    fn flush(self: *DirBatch, queue: *queue_mod.WorkQueue) !void {
        if (self.len == 0) return;
        queue.enqueueMany(self.items[0..self.len]) catch |err| {
            self.abandon();
            return err;
        };
        self.len = 0;
    }

    fn abandon(self: *DirBatch) void {
        for (self.items[0..self.len]) |item| {
            if (item.dir) |dir| closeOwned(dir);
        }
        self.len = 0;
    }
};

/// 子ディレクトリをツリーに足す。opened があるときはその fd をバッチへ渡す。
/// パス文字列では開き直さない。失敗時に opened を閉じる。
fn adoptChild(
    ctx: *WorkerContext,
    allocator: std.mem.Allocator,
    parent: *ScanNode,
    parent_path: []const u8,
    name: []const u8,
    child_dir: ?std.fs.Dir,
    batch: *DirBatch,
) !void {
    const child_name = allocator.dupe(u8, name) catch |err| {
        if (child_dir) |opened| closeOwned(opened);
        return err;
    };
    const child_path = std.fs.path.join(allocator, &.{ parent_path, name }) catch |err| {
        allocator.free(child_name);
        if (child_dir) |opened| closeOwned(opened);
        return err;
    };
    const child_node = allocator.create(ScanNode) catch |err| {
        allocator.free(child_path);
        allocator.free(child_name);
        if (child_dir) |opened| closeOwned(opened);
        return err;
    };
    child_node.* = .{
        .name = child_name,
        .path = child_path,
        .parent = parent,
    };
    parent.addChild(allocator, child_node) catch |err| {
        allocator.destroy(child_node);
        allocator.free(child_path);
        allocator.free(child_name);
        if (child_dir) |opened| closeOwned(opened);
        return err;
    };
    parent.addDir();
    if (child_dir) |opened| {
        try batch.push(ctx.queue, .{ .path = child_path, .context = child_node, .dir = opened });
    }
}

fn processDir(ctx: *WorkerContext, allocator: std.mem.Allocator, item: queue_mod.WorkItem) !void {
    // キューに載った fd を使う。絶対パスの開き直しは、途中の要素が
    // リンクに差し替わるとツリーの外を読んでしまう。
    var dir = item.dir orelse return error.FileNotFound;
    defer dir.close();
    const node: *ScanNode = @ptrCast(@alignCast(item.context orelse return));

    const dir_stat = posix.fstat(dir.fd) catch |err| {
        recordScanError(ctx, item.path, null, err);
        return;
    };
    node.dev = devToU64(dir_stat.dev);
    node.ino = inoToU64(dir_stat.ino);
    if (!ctx.cross_mount and dir_stat.dev != ctx.root_dev) return;

    // Check before scheduling children, even when --exclude hides .git.
    if (ctx.projects) {
        if (posix.fstatat(dir.fd, ".git", if (ctx.follow_symlinks) 0 else posix.AT.SYMLINK_NOFOLLOW)) |marker| {
            node.git_root = posix.S.ISDIR(marker.mode) or posix.S.ISREG(marker.mode);
        } else |err| {
            if (err != error.FileNotFound) recordScanError(ctx, item.path, ".git", err);
        }
    }
    const selection = FileSelection.forDirectory(ctx, node);

    var batch = DirBatch{};
    errdefer batch.abandon();

    var iter = dir.iterate();
    while (true) {
        const entry = iter.next() catch |err| {
            recordScanError(ctx, item.path, null, err);
            break;
        } orelse break;
        if (ctx.projects and std.mem.eql(u8, entry.name, ".git")) continue;
        var kind = entry.kind;
        if (kind == .unknown) {
            const st = dir.statFile(entry.name) catch |err| {
                recordScanError(ctx, item.path, entry.name, err);
                continue;
            };
            kind = st.kind;
        }

        switch (kind) {
            .file => accountFile(selection, ctx, dir, node, entry.name, false),
            .sym_link => {
                if (!ctx.follow_symlinks) continue;
                const st = dir.statFile(entry.name) catch |err| {
                    recordScanError(ctx, item.path, entry.name, err);
                    continue;
                };
                switch (st.kind) {
                    .file => accountFile(selection, ctx, dir, node, entry.name, true),
                    .directory => {
                        // 除外ディレクトリは開かない。中は走査せず、合計にも入れない。
                        if (nameExcluded(ctx, entry.name)) continue;
                        // 親 fd から最終要素だけ辿る。途中のパスは解決し直さない。
                        var child_dir = dir.openDir(entry.name, .{
                            .iterate = true,
                            .no_follow = false,
                        }) catch |err| {
                            recordScanError(ctx, item.path, entry.name, err);
                            continue;
                        };
                        const target = posix.fstat(child_dir.fd) catch |err| {
                            child_dir.close();
                            recordScanError(ctx, item.path, entry.name, err);
                            continue;
                        };
                        if (!ctx.cross_mount and target.dev != ctx.root_dev) {
                            child_dir.close();
                            continue;
                        }
                        const first_visit = ctx.visited.claim(target.dev, target.ino) catch |err| {
                            child_dir.close();
                            recordScanError(ctx, item.path, entry.name, err);
                            continue;
                        };
                        if (!first_visit) {
                            child_dir.close();
                            var warn_buf: [std.fs.max_path_bytes * 2 + 80]u8 = undefined;
                            const warn_msg = formatLoopWarning(&warn_buf, item.path, entry.name) catch
                                "sz: warning: symlink loop detected\n";
                            ctx.warn_mutex.lock();
                            defer ctx.warn_mutex.unlock();
                            std.fs.File.stderr().writeAll(warn_msg) catch {};
                            continue;
                        }
                        try adoptChild(ctx, allocator, node, item.path, entry.name, child_dir, &batch);
                    },
                    else => {},
                }
            },
            .directory => {
                // 除外ディレクトリは開かない。中は走査せず、合計にも入れない。
                if (nameExcluded(ctx, entry.name)) continue;
                const opened = dir.openDir(entry.name, .{
                    .iterate = true,
                    .no_follow = true,
                }) catch |err| {
                    recordScanError(ctx, item.path, entry.name, err);
                    try adoptChild(ctx, allocator, node, item.path, entry.name, null, &batch);
                    continue;
                };
                try adoptChild(ctx, allocator, node, item.path, entry.name, opened, &batch);
            },
            else => {},
        }
    }
    try batch.flush(ctx.queue);
}

// ─── tests ───────────────────────────────────────────────────────────────────

fn enqueueScan(q: *queue_mod.WorkQueue, path: []const u8, node: *ScanNode) !void {
    var dir = try std.fs.openDirAbsolute(path, .{ .iterate = true, .no_follow = true });
    errdefer dir.close();
    try q.enqueue(.{ .path = path, .context = node, .dir = dir });
}

fn freeScanTree(allocator: std.mem.Allocator, node: *ScanNode) void {
    for (node.children.items) |child| {
        freeScanTree(allocator, child);
        allocator.free(child.path);
        allocator.free(child.name);
        allocator.destroy(child);
    }
    node.children.deinit(allocator);
}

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

    try enqueueScan(&q, dir_path_copy, &root_node);
    q.close();
    workerFn(&ctx);

    try std.testing.expectEqual(@as(u64, 10), root_node.total_size);
    try std.testing.expectEqual(@as(u32, 2), root_node.file_count);
}

test "worker: file sizes are accumulated" {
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

    try enqueueScan(&q, dir_path_copy, &root_node);
    q.close();

    // ワーカーを同期実行
    workerFn(&ctx);

    try std.testing.expectEqual(@as(u64, 11), root_node.total_size);
    try std.testing.expectEqual(@as(u32, 2), root_node.file_count);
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

    try enqueueScan(&q, dir_path_copy, &root_node);
    q.close();

    workerFn(&ctx);

    try std.testing.expectEqual(@as(u32, 2), root_node.dir_count);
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

    accountFile(.all, &ctx, tmp.dir, &node, "missing.txt", false);

    try std.testing.expectEqual(@as(u32, 0), node.file_count);
    try std.testing.expectEqual(@as(u64, 0), node.total_size);
    try std.testing.expectEqual(@as(u32, 1), ctx.skip_errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), ctx.perm_errors.load(.monotonic));
}

test "worker: non-permission open failure increments skip_errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink("/no/such/dir", "missing-dir", .{ .is_directory = true });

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
    defer freeScanTree(allocator, &node);
    const root_stat = try posix.fstat(tmp.dir.fd);
    var ctx = testingContext(allocator, &q, root_stat.dev, &hardlinks, &visited);
    ctx.follow_symlinks = true;

    try enqueueScan(&q, dir_path_copy, &node);
    q.close();
    workerFn(&ctx);

    try std.testing.expectEqual(@as(u32, 0), ctx.perm_errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), ctx.skip_errors.load(.monotonic));
}

test "worker: replaced intermediate directory is not followed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("tree/a/b");
    try tmp.dir.makePath("outside/b");
    {
        var inside = try tmp.dir.openDir("tree/a/b", .{});
        defer inside.close();
        const f = try inside.createFile("inside", .{});
        defer f.close();
        try f.writeAll("keep"); // 4 bytes
    }
    {
        var secret_dir = try tmp.dir.openDir("outside/b", .{});
        defer secret_dir.close();
        const f = try secret_dir.createFile("secret", .{});
        defer f.close();
        try f.writeAll("SECRET!"); // 7 bytes
    }

    const allocator = std.testing.allocator;
    var q = queue_mod.WorkQueue.init(allocator);
    defer q.deinit();
    defer {
        q.close();
        while (q.dequeue()) |item| {
            if (item.dir) |opened| closeOwned(opened);
            q.finishWorker();
        }
    }
    var hardlinks = HardlinkSet.init(allocator);
    defer hardlinks.deinit();
    var visited = VisitedSet.init(allocator);
    defer visited.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tree_path = try tmp.dir.realpath("tree", &path_buf);
    const tree_path_copy = try allocator.dupe(u8, tree_path);
    defer allocator.free(tree_path_copy);

    var root_node = ScanNode{ .name = "tree", .path = tree_path_copy };
    defer freeScanTree(allocator, &root_node);
    var tree_fd = try tmp.dir.openDir("tree", .{});
    defer tree_fd.close();
    const root_stat = try posix.fstat(tree_fd.fd);
    var ctx = testingContext(allocator, &q, root_stat.dev, &hardlinks, &visited);

    try enqueueScan(&q, tree_path_copy, &root_node);
    const root_item = q.dequeue() orelse return error.TestUnexpectedResult;
    defer q.finishWorker();
    try processDir(&ctx, allocator, root_item);

    const a_item = q.dequeue() orelse return error.TestUnexpectedResult;
    defer q.finishWorker();
    try processDir(&ctx, allocator, a_item);

    // b を開いたあとで、途中の a をツリー外へのリンクに差し替える。
    try posix.renameat(tree_fd.fd, "a", tree_fd.fd, "a.saved");
    var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside = try tmp.dir.realpath("outside", &outside_buf);
    try tree_fd.symLink(outside, "a", .{ .is_directory = true });

    const b_item = q.dequeue() orelse return error.TestUnexpectedResult;
    defer q.finishWorker();
    try processDir(&ctx, allocator, b_item);

    try std.testing.expectEqual(@as(usize, 1), root_node.children.items.len);
    const a_node = root_node.children.items[0];
    try std.testing.expectEqualStrings("a", a_node.name);
    try std.testing.expectEqual(@as(usize, 1), a_node.children.items.len);
    const b_node = a_node.children.items[0];
    try std.testing.expectEqualStrings("b", b_node.name);
    try std.testing.expectEqual(@as(u64, 4), b_node.total_size);
    try std.testing.expectEqual(@as(u32, 1), b_node.file_count);

    var saved = try tmp.dir.openDir("tree/a.saved/b", .{});
    defer saved.close();
    const saved_st = try posix.fstat(saved.fd);
    var outside_b = try tmp.dir.openDir("outside/b", .{});
    defer outside_b.close();
    const outside_st = try posix.fstat(outside_b.fd);
    try std.testing.expectEqual(devToU64(saved_st.dev), b_node.dev);
    try std.testing.expectEqual(inoToU64(saved_st.ino), b_node.ino);
    try std.testing.expect(b_node.ino != inoToU64(outside_st.ino));

    const secret = try outside_b.openFile("secret", .{});
    secret.close();
}

test "worker: exclude_patterns does not enqueue matching directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("sub");
    {
        var sub = try tmp.dir.openDir("sub", .{});
        defer sub.close();
        const f = try sub.createFile("a.txt", .{});
        defer f.close();
        try f.writeAll("hello"); // 5
    }
    try tmp.dir.makePath("node_modules/noaccess");
    {
        var nm = try tmp.dir.openDir("node_modules", .{});
        defer nm.close();
        const f = try nm.createFile("b.txt", .{});
        defer f.close();
        try f.writeAll("01234567"); // 8
    }
    {
        var denied_dir = try tmp.dir.openDir("node_modules/noaccess", .{});
        defer denied_dir.close();
        const f = try denied_dir.createFile("c.txt", .{});
        defer f.close();
        try f.writeAll("secret");
    }
    var denied_buf: [std.fs.max_path_bytes]u8 = undefined;
    const denied_path = try tmp.dir.realpath("node_modules/noaccess", &denied_buf);
    try posix.fchmodat(posix.AT.FDCWD, denied_path, 0o000, 0);
    defer posix.fchmodat(posix.AT.FDCWD, denied_path, 0o755, 0) catch {};

    const allocator = std.testing.allocator;
    var q = queue_mod.WorkQueue.init(allocator);
    defer q.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try tmp.dir.realpath(".", &path_buf);
    const dir_path_copy = try allocator.dupe(u8, dir_path);
    defer allocator.free(dir_path_copy);

    var root_node = ScanNode{ .name = ".", .path = dir_path_copy };
    defer freeScanTree(allocator, &root_node);

    const root_stat = try posix.fstat(tmp.dir.fd);
    const exclude = [_][]const u8{"node_modules"};
    var hardlinks = HardlinkSet.init(allocator);
    defer hardlinks.deinit();
    var visited = VisitedSet.init(allocator);
    defer visited.deinit();
    var ctx = testingContext(allocator, &q, root_stat.dev, &hardlinks, &visited);
    ctx.exclude_patterns = &exclude;

    try enqueueScan(&q, dir_path_copy, &root_node);
    q.close();
    workerFn(&ctx);

    // 中の権限エラーは、ディレクトリを開いていれば 1 になる。
    try std.testing.expectEqual(@as(u32, 0), ctx.perm_errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), ctx.skip_errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), root_node.dir_count);
    try std.testing.expectEqual(@as(usize, 1), root_node.children.items.len);
    const sub = root_node.children.items[0];
    try std.testing.expectEqualStrings("sub", sub.name);
    try std.testing.expectEqual(@as(u64, 5), sub.total_size);
    try std.testing.expectEqual(@as(u32, 1), sub.file_count);
    try std.testing.expectEqual(@as(u64, 0), root_node.total_size);
}
