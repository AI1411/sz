const std = @import("std");
const types = @import("types");
const pattern_filter = @import("pattern");
const size_filter = @import("size.zig");
const age_filter = @import("age.zig");

fn sizeDescending(_: void, a: types.DirEntry, b: types.DirEntry) bool {
    return a.total_size > b.total_size;
}

fn subOrZero(comptime T: type, a: T, b: T) T {
    return if (a >= b) a - b else 0;
}

fn aggregatesDiffer(a: types.DirEntry, b: types.DirEntry) bool {
    return a.total_size != b.total_size or
        a.file_count != b.file_count or
        a.dir_count != b.dir_count or
        a.children.len != b.children.len;
}

const DirectContribution = struct {
    size: u64,
    files: u32,
    dirs: u32,
};

/// 子ディレクトリを除いた、このノード直下の分。
/// スキャン結果は total = 直下ファイル + 子の total、
/// dirs = 直下の子ディレクトリ数 + 子の dirs、という形で保持している。
fn directContribution(entry: *const types.DirEntry) DirectContribution {
    var child_size: u64 = 0;
    var child_files: u32 = 0;
    var child_dirs: u32 = 0;
    for (entry.children) |child| {
        child_size += child.total_size;
        child_files += child.file_count;
        child_dirs += child.dir_count;
    }
    return .{
        .size = subOrZero(u64, entry.total_size, child_size),
        .files = subOrZero(u32, entry.file_count, child_files),
        .dirs = subOrZero(u32, entry.dir_count, child_dirs),
    };
}

fn displayFiltersOff(
    exclude_patterns: []const []const u8,
    only_patterns: []const []const u8,
    min_size: ?u64,
    max_size: ?u64,
    older_days: ?u32,
) bool {
    return exclude_patterns.len == 0 and
        only_patterns.len == 0 and
        min_size == null and
        max_size == null and
        older_days == null;
}

/// DirEntry ツリーを再帰的にフィルタリングして新しいツリーを返す。
/// 除外したエントリは合計サイズ・ファイル数・ディレクトリ数に含めない。
/// --exclude に一致するディレクトリはスキャン時に辿らない。ここでの除外は、
/// スキャン前の木と、開いたあとで残ったエントリ向けの再集計。
/// --exclude / --min / --max / --older では、残したディレクトリ直下のファイルは残す。
/// --only のファイルはスキャン時に絞り込んである。--assert-max と割合バーはこの再集計値を使う。
/// 表示フィルタが無いときは木を複製しない。
pub fn filterTree(
    allocator: std.mem.Allocator,
    entry: *const types.DirEntry,
    exclude_patterns: []const []const u8,
    only_patterns: []const []const u8,
    min_size: ?u64,
    max_size: ?u64,
    older_days: ?u32,
    now_sec: i64,
) !types.DirEntry {
    if (displayFiltersOff(exclude_patterns, only_patterns, min_size, max_size, older_days)) {
        return entry.*;
    }

    var filtered: std.ArrayList(types.DirEntry) = .{};
    var order_changed = false;
    for (entry.children) |*child| {
        const name = child.nameSlice();

        // --exclude: マッチしたら除外
        if (exclude_patterns.len > 0 and pattern_filter.matchAny(exclude_patterns, name)) {
            order_changed = true;
            continue;
        }
        // --only: ディレクトリ名が一致しなければ、一致ファイルを持つ子孫だけ残す。
        // ファイルはツリーに載らないため、スキャン時にパターンへ一致したものだけが file_count に入る。
        if (only_patterns.len > 0 and !pattern_filter.matchAnyIgnoreCase(only_patterns, name)) {
            const sub = try filterTree(allocator, child, exclude_patterns, only_patterns, min_size, max_size, older_days, now_sec);
            if (sub.children.len == 0 and sub.file_count == 0) {
                order_changed = true;
                continue;
            }
            if (aggregatesDiffer(sub, child.*)) order_changed = true;
            try filtered.append(allocator, sub);
            continue;
        }
        // --min / --max: サイズフィルタ（除外前の合計で判定する）
        if (!size_filter.matchSize(child.total_size, min_size, max_size)) {
            order_changed = true;
            continue;
        }
        // --older: 配下ファイルの最大 mtime で判定する。
        // このディレクトリが新しくても、古い子孫は残す。
        const sub = try filterTree(allocator, child, exclude_patterns, only_patterns, min_size, max_size, older_days, now_sec);
        const self_old = age_filter.matchOlder(child.mtime, now_sec, older_days);
        if (older_days != null and !self_old and sub.children.len == 0) {
            order_changed = true;
            continue;
        }
        if (aggregatesDiffer(sub, child.*)) order_changed = true;
        try filtered.append(allocator, sub);
    }

    // 子孫のサイズが変わったときだけ並べ直す。フィルタなしでは元の順序を保つ。
    if (order_changed) {
        std.sort.block(types.DirEntry, filtered.items, {}, sizeDescending);
    }

    const direct = directContribution(entry);
    const removed_dirs = subOrZero(u32, @intCast(entry.children.len), @intCast(filtered.items.len));
    var total_size = direct.size;
    var file_count = direct.files;
    var dir_count = subOrZero(u32, direct.dirs, removed_dirs);
    for (filtered.items) |child| {
        total_size += child.total_size;
        file_count += child.file_count;
        dir_count += child.dir_count;
    }

    return types.DirEntry{
        .name = entry.name,
        .name_len = entry.name_len,
        .total_size = total_size,
        .file_count = file_count,
        .dir_count = dir_count,
        .children = try filtered.toOwnedSlice(allocator),
        .depth = entry.depth,
        .mtime = entry.mtime,
        .dev = entry.dev,
        .ino = entry.ino,
        .git_root = entry.git_root,
    };
}

fn fixtureEntry(
    name: []const u8,
    total_size: u64,
    file_count: u32,
    dir_count: u32,
    children: []types.DirEntry,
) types.DirEntry {
    return .{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = total_size,
        .file_count = file_count,
        .dir_count = dir_count,
        .children = children,
        .depth = 0,
    };
}

fn filterAlloc(allocator: std.mem.Allocator, entry: *const types.DirEntry, exclude: []const []const u8, min_size: ?u64, max_size: ?u64, older_days: ?u32, now_sec: i64) !types.DirEntry {
    return filterTree(allocator, entry, exclude, &.{}, min_size, max_size, older_days, now_sec);
}

// 除外した子は合計・件数から落ち、直下ファイルは残る。
// --assert-max はこの再集計後の total_size と比較する。
test "filterTree: excluded entries leave totals used by --assert-max" {
    const big_size: u64 = 20 * 1024 * 1024;
    const src_size: u64 = 100 * 1024;
    const direct_size: u64 = 512;

    const pkg = fixtureEntry("pkg", big_size, 1, 0, &.{});
    var nm_children = [_]types.DirEntry{pkg};
    const node_modules = fixtureEntry("node_modules", big_size, 1, 1, &nm_children);
    const src = fixtureEntry("src", src_size, 1, 0, &.{});
    var root_children = [_]types.DirEntry{ node_modules, src };
    var root = fixtureEntry(
        "t",
        big_size + src_size + direct_size,
        3,
        3,
        &root_children,
    );

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{"node_modules"}, null, null, null, 0);

    const kept = src_size + direct_size;
    try std.testing.expectEqual(kept, filtered.total_size);
    try std.testing.expectEqual(@as(u32, 2), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), filtered.children.len);
    try std.testing.expectEqualStrings("src", filtered.children[0].nameSlice());
    try std.testing.expectEqual(src_size, filtered.children[0].total_size);
    try std.testing.expect(filtered.total_size <= 10 * 1024 * 1024);
}

test "filterTree: nested exclude updates ancestors and sibling order" {
    const huge = fixtureEntry("huge", 1_000_000, 1, 0, &.{});
    var big_children = [_]types.DirEntry{huge};
    const big = fixtureEntry("big", 1_000_000, 1, 1, &big_children);
    const small = fixtureEntry("small", 1_000, 1, 0, &.{});
    var root_children = [_]types.DirEntry{ big, small };
    var root = fixtureEntry("root", 1_001_000, 2, 3, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{"huge"}, null, null, null, 0);

    try std.testing.expectEqual(@as(u64, 1_000), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 1), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 2), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 2), filtered.children.len);
    try std.testing.expectEqualStrings("small", filtered.children[0].nameSlice());
    try std.testing.expectEqual(@as(u64, 1_000), filtered.children[0].total_size);
    try std.testing.expectEqualStrings("big", filtered.children[1].nameSlice());
    try std.testing.expectEqual(@as(u64, 0), filtered.children[1].total_size);
    try std.testing.expectEqual(@as(u32, 0), filtered.children[1].file_count);
    try std.testing.expectEqual(@as(u32, 0), filtered.children[1].dir_count);
}

test "filterTree: min and max drop children from parent totals" {
    const big = fixtureEntry("big", 2_000_000, 2, 0, &.{});
    const small = fixtureEntry("small", 100, 1, 0, &.{});
    var root_children = [_]types.DirEntry{ big, small };
    var root = fixtureEntry("root", 2_000_100, 3, 2, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const alloc = arena_inst.allocator();

    const min_filtered = try filterAlloc(alloc, &root, &.{}, 1_000_000, null, null, 0);
    try std.testing.expectEqual(@as(u64, 2_000_000), min_filtered.total_size);
    try std.testing.expectEqual(@as(u32, 2), min_filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), min_filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), min_filtered.children.len);
    try std.testing.expectEqualStrings("big", min_filtered.children[0].nameSlice());

    const max_filtered = try filterAlloc(alloc, &root, &.{}, null, 1_000, null, 0);
    try std.testing.expectEqual(@as(u64, 100), max_filtered.total_size);
    try std.testing.expectEqual(@as(u32, 1), max_filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), max_filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), max_filtered.children.len);
    try std.testing.expectEqualStrings("small", max_filtered.children[0].nameSlice());
}

test "filterTree: older drops recent children from parent totals" {
    const now: i64 = 1_700_000_000;
    var old = fixtureEntry("old", 400, 1, 0, &.{});
    old.mtime = now - 40 * 86400;
    var recent = fixtureEntry("recent", 9_000, 4, 0, &.{});
    recent.mtime = now - 86400;
    var root_children = [_]types.DirEntry{ old, recent };
    var root = fixtureEntry("root", 9_400, 5, 2, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{}, null, null, 30, now);

    try std.testing.expectEqual(@as(u64, 400), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 1), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 1), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 1), filtered.children.len);
    try std.testing.expectEqualStrings("old", filtered.children[0].nameSlice());
}

test "filterTree: older keeps old descendants when the parent is newer" {
    const now: i64 = 1_700_000_000;
    var old_child = fixtureEntry("oldchild", 400, 1, 0, &.{});
    old_child.mtime = now - 40 * 86400;
    var parent_children = [_]types.DirEntry{old_child};
    var parent = fixtureEntry("parent", 5_400, 3, 1, &parent_children);
    parent.mtime = now - 86400;
    var root_children = [_]types.DirEntry{parent};
    var root = fixtureEntry("root", 5_400, 3, 2, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{}, null, null, 30, now);

    try std.testing.expectEqual(@as(usize, 1), filtered.children.len);
    try std.testing.expectEqualStrings("parent", filtered.children[0].nameSlice());
    try std.testing.expectEqual(@as(usize, 1), filtered.children[0].children.len);
    try std.testing.expectEqualStrings("oldchild", filtered.children[0].children[0].nameSlice());
    try std.testing.expectEqual(@as(u64, 400), filtered.children[0].children[0].total_size);
    // 残したディレクトリの直下ファイルは合計に残る。
    try std.testing.expectEqual(@as(u64, 5_400), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 3), filtered.file_count);
}

test "filterTree: unknown mtime is not treated as old" {
    const now: i64 = 1_700_000_000;
    var unknown = fixtureEntry("unknown", 100, 1, 0, &.{});
    unknown.mtime = 0;
    var root_children = [_]types.DirEntry{unknown};
    var root = fixtureEntry("root", 100, 1, 1, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{}, null, null, 30, now);

    try std.testing.expectEqual(@as(usize, 0), filtered.children.len);
    try std.testing.expectEqual(@as(u64, 0), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 0), filtered.file_count);
}

test "filterTree: no filters keep aggregates and child order" {
    const a = fixtureEntry("a", 10, 1, 0, &.{});
    const b = fixtureEntry("b", 10, 1, 0, &.{});
    var root_children = [_]types.DirEntry{ a, b };
    var root = fixtureEntry("root", 25, 4, 2, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const filtered = try filterAlloc(arena_inst.allocator(), &root, &.{}, null, null, null, 0);

    try std.testing.expectEqual(@as(u64, 25), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 4), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 2), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 2), filtered.children.len);
    try std.testing.expectEqualStrings("a", filtered.children[0].nameSlice());
    try std.testing.expectEqualStrings("b", filtered.children[1].nameSlice());
    try std.testing.expectEqual(root.children.ptr, filtered.children.ptr);
}

test "filterTree: no filters does not allocate a copy" {
    const child = fixtureEntry("a", 10, 1, 0, &.{});
    var root_children = [_]types.DirEntry{child};
    var root = fixtureEntry("root", 10, 1, 1, &root_children);

    const filtered = try filterTree(std.testing.allocator, &root, &.{}, &.{}, null, null, null, 0);
    try std.testing.expectEqual(root.children.ptr, filtered.children.ptr);
    try std.testing.expectEqual(root.total_size, filtered.total_size);
    try std.testing.expectEqual(root.file_count, filtered.file_count);
}

test "filterTree: only drops directories whose totals no longer include matches" {
    const logs = fixtureEntry("logs", 10, 2, 0, &.{});
    const media = fixtureEntry("media", 7, 0, 0, &.{});
    const inner = fixtureEntry("app", 4, 1, 0, &.{});
    var nested_children = [_]types.DirEntry{inner};
    const nested = fixtureEntry("nested", 4, 1, 1, &nested_children);
    var root_children = [_]types.DirEntry{ logs, media, nested };
    var root = fixtureEntry("root", 21, 3, 4, &root_children);

    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const only = [_][]const u8{"*.log"};
    const filtered = try filterTree(arena_inst.allocator(), &root, &.{}, &only, null, null, null, 0);

    // media は一致ファイルを持たないので、その 7 バイトは親の合計から落ちる。
    try std.testing.expectEqual(@as(u64, 14), filtered.total_size);
    try std.testing.expectEqual(@as(u32, 3), filtered.file_count);
    try std.testing.expectEqual(@as(u32, 3), filtered.dir_count);
    try std.testing.expectEqual(@as(usize, 2), filtered.children.len);
    try std.testing.expectEqualStrings("logs", filtered.children[0].nameSlice());
    try std.testing.expectEqual(@as(u64, 10), filtered.children[0].total_size);
    try std.testing.expectEqual(@as(u32, 2), filtered.children[0].file_count);
    try std.testing.expectEqualStrings("nested", filtered.children[1].nameSlice());
    try std.testing.expectEqual(@as(u64, 4), filtered.children[1].total_size);
    try std.testing.expectEqual(@as(u32, 1), filtered.children[1].file_count);
}
