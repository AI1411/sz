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
    target: union(enum) {
        files: *Ranking,
        ext: *Extensions,
        duplicates: *@import("duplicates.zig").Candidates,
    },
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

pub const Extensions = struct {
    pub const Group = struct {
        suffix: []const u8,
        size: u64 = 0,
        count: u64 = 0,

        pub fn descending(_: void, a: Group, b: Group) bool {
            if (a.size != b.size) return a.size > b.size;
            return std.mem.lessThan(u8, a.suffix, b.suffix);
        }
    };

    // Only used during worker collection. The scanner has its own worker arenas.
    arena: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    groups: std.StringArrayHashMapUnmanaged(Group) = .{},
    owners: std.AutoHashMapUnmanaged(u128, []const u8) = .{},

    pub fn add(self: *Extensions, name: []const u8, size: u64, link: ?u128) !void {
        const ext = std.fs.path.extension(name);
        var buf: [std.fs.max_name_bytes]u8 = undefined;
        const suffix = if (ext.len <= 1) "" else std.ascii.lowerString(&buf, ext);
        self.mutex.lock();
        defer self.mutex.unlock();
        const group = self.groups.getPtr(suffix) orelse blk: {
            const key = try self.arena.dupe(u8, suffix);
            try self.groups.put(self.arena, key, .{ .suffix = key });
            break :blk self.groups.getPtr(key).?;
        };
        group.count += 1;
        // Assign shared bytes to the first suffix alphabetically, independent of worker order.
        if (link) |id| {
            const owner = try self.owners.getOrPut(self.arena, id);
            if (owner.found_existing) {
                if (!std.mem.lessThan(u8, suffix, owner.value_ptr.*)) return;
                self.groups.getPtr(owner.value_ptr.*).?.size -|= size;
            }
            owner.value_ptr.* = group.suffix;
        }
        group.size += size;
    }
};
