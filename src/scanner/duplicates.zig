const std = @import("std");
const posix = std.posix;
const term_safe = @import("term_safe");

const Candidate = struct {
    path: []const u8,
    dev: posix.dev_t,
    ino: posix.ino_t,
    length: u64,
    size: u64,
    mtime: i128,
    ctime: i128,
    digest: [32]u8 = undefined,

    fn sameFile(self: Candidate, stat: posix.Stat) bool {
        const info = std.fs.File.Stat.fromPosix(stat);
        return info.kind == .file and stat.dev == self.dev and stat.ino == self.ino and
            self.length == info.size and self.mtime == info.mtime and self.ctime == info.ctime;
    }

    fn hash(self: *Candidate, follow: bool) !void {
        // A reachable file name can push the full path past PATH_MAX.
        var parent: ?std.fs.Dir = null;
        defer if (parent) |*dir| dir.close();
        if (self.path.len >= std.fs.max_path_bytes) {
            parent = try std.fs.openDirAbsolute("/", .{});
            var parts = std.mem.tokenizeScalar(u8, std.fs.path.dirname(self.path).?, '/');
            while (parts.next()) |part| {
                const next = try parent.?.openDir(part, .{ .no_follow = !follow });
                parent.?.close();
                parent = next;
            }
        }
        const dir_fd = if (parent) |dir| dir.fd else posix.AT.FDCWD;
        const path = if (parent != null) std.fs.path.basename(self.path) else self.path;
        const file = std.fs.File{ .handle = try posix.openat(dir_fd, path, .{
            .ACCMODE = .RDONLY,
            .NONBLOCK = true,
            .NOFOLLOW = !follow,
            .CLOEXEC = true,
        }, 0) };
        defer file.close();
        if (!self.sameFile(try posix.fstat(file.handle))) return error.FileChanged;
        var hasher = std.crypto.hash.Blake3.init(.{});
        var buffer: [64 * 1024]u8 = undefined;
        var remaining = self.length;
        while (remaining != 0) {
            const n = try file.read(buffer[0..@min(remaining, buffer.len)]);
            if (n == 0) return error.FileChanged;
            hasher.update(buffer[0..n]);
            remaining -= n;
        }
        if (!self.sameFile(try posix.fstat(file.handle))) return error.FileChanged;
        if (try file.read(buffer[0..1]) != 0) return error.FileChanged;
        hasher.final(&self.digest);
    }

    fn bySize(_: void, a: Candidate, b: Candidate) bool {
        if (a.length != b.length) return a.length > b.length;
        return std.mem.lessThan(u8, a.path, b.path);
    }

    fn byContent(_: void, a: Candidate, b: Candidate) bool {
        return std.mem.lessThan(u8, &a.digest, &b.digest);
    }
};

pub const Candidates = struct {
    arena: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    files: std.AutoArrayHashMapUnmanaged(u128, Candidate) = .{},

    pub fn add(self: *Candidates, dir: []const u8, name: []const u8, id: u128, stat: posix.Stat, size: u64) !void {
        const info = std.fs.File.Stat.fromPosix(stat);
        if (info.kind != .file) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        const path = try std.fs.path.join(self.arena, &.{ dir, name });
        const entry = try self.files.getOrPut(self.arena, id);
        if (entry.found_existing and !std.mem.lessThan(u8, path, entry.value_ptr.path)) return;
        entry.value_ptr.* = .{
            .path = path,
            .dev = stat.dev,
            .ino = stat.ino,
            .length = info.size,
            .size = size,
            .mtime = info.mtime,
            .ctime = info.ctime,
        };
    }

    pub fn totalSize(self: *Candidates) u64 {
        var total: u64 = 0;
        for (self.files.values()) |file| total += file.size;
        return total;
    }

    pub fn render(self: *Candidates, writer: *std.Io.Writer, follow: bool) !bool {
        const files = self.files.values();
        std.mem.sort(Candidate, files, {}, Candidate.bySize);
        var complete = true;
        var total: u64 = 0;
        var start: usize = 0;
        while (start < files.len) {
            var end = start + 1;
            while (end < files.len and files[end].length == files[start].length) end += 1;
            if (end - start > 1) {
                var used = start;
                for (files[start..end]) |*file| {
                    file.hash(follow) catch |err| {
                        try writer.print("unreadable ({s})  ", .{@errorName(err)});
                        try term_safe.write(writer, file.path);
                        try writer.writeByte('\n');
                        complete = false;
                        continue;
                    };
                    files[used] = file.*;
                    used += 1;
                }
                total += try renderGroups(writer, files[start..used]);
            }
            start = end;
        }
        try writer.print("Duplicate total: {d} bytes\n", .{total});
        return complete;
    }
};

fn renderGroups(writer: *std.Io.Writer, files: []Candidate) !u64 {
    // Stable sort keeps the lexicographically first path as the original.
    std.mem.sort(Candidate, files, {}, Candidate.byContent);
    var total: u64 = 0;
    var start: usize = 0;
    while (start < files.len) {
        var end = start + 1;
        while (end < files.len and std.mem.eql(u8, &files[start].digest, &files[end].digest)) end += 1;
        if (end - start > 1) {
            var duplicate: u64 = 0;
            for (files[start + 1 .. end]) |file| duplicate += file.size;
            total += duplicate;
            try writer.print("{d} copies  {d} duplicate bytes\n", .{ end - start, duplicate });
            for (files[start..end]) |file| {
                try writer.writeAll("  ");
                try term_safe.write(writer, file.path);
                try writer.writeByte('\n');
            }
        }
        start = end;
    }
    return total;
}
