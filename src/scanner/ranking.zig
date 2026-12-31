const std = @import("std");

pub const Row = struct {
    path: []const u8,
    size: u64,

    pub fn descending(_: void, a: Row, b: Row) bool {
        return leastFirst({}, a, b) == .gt;
    }

    // 同サイズなら辞書順で後のパスを先に取り出す。
    fn leastFirst(_: void, a: Row, b: Row) std.math.Order {
        if (a.size != b.size) return std.math.order(a.size, b.size);
        return std.mem.order(u8, b.path, a.path);
    }
};

const Heap = std.PriorityQueue(Row, void, Row.leastFirst);

/// --files のときだけ全ワーカーで共有。走査用アリーナの解放後もパスを保持する。
pub const Ranking = struct {
    mutex: std.Thread.Mutex = .{},
    heap: Heap = Heap.init(std.heap.smp_allocator, {}),
    limit: usize,
    pub fn deinit(self: *Ranking) void {
        for (self.heap.items) |row| self.heap.allocator.free(row.path);
        self.heap.deinit();
    }

    pub fn consider(self: *Ranking, dir: []const u8, name: []const u8, size: u64) !void {
        if (self.limit == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        const full = self.heap.count() == self.limit;
        if (full and size < self.heap.peek().?.size) return;

        const allocator = self.heap.allocator;
        const path = try std.fs.path.join(allocator, &.{ dir, name });
        const row = Row{ .path = path, .size = size };
        if (full) {
            if (!Row.descending({}, row, self.heap.peek().?)) {
                allocator.free(path);
                return;
            }
            allocator.free(self.heap.remove().path);
        }
        errdefer allocator.free(path);
        try self.heap.add(row);
    }
};

pub const FileReport = struct {
    ranking: *Ranking,
    min: u64,
    max: u64,
    older_than: ?i64,

    pub fn matches(self: *const FileReport, size: u64, mtime: i64) bool {
        if (self.older_than) |cutoff| {
            if (mtime <= 0 or mtime >= cutoff) return false;
        }
        return size >= self.min and size <= self.max;
    }
};
