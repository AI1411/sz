const std = @import("std");
const types = @import("types");
const term_safe = @import("term_safe");

/// CSV 出力オプション
pub const CsvOptions = struct {
    /// 親パスプレフィックス（先頭スラッシュ除去のため）
    root_path: []const u8 = ".",
};

/// DirEntry ツリーを CSV 形式で writer に出力する。
/// フォーマット: path,size_bytes,files,dirs,percentage
/// パスは RFC 4180 でクォートし、表計算ソフトが数式とみなす先頭文字は無害化する。
/// 端末に書く前に 0x00-0x1F と 0x7F を `?` に置換する。
pub fn render(
    writer: anytype,
    allocator: std.mem.Allocator,
    root: *const types.DirEntry,
    opts: CsvOptions,
) !void {
    // ヘッダー行
    try writer.writeAll("path,size_bytes,files,dirs,percentage\n");
    // ルート直下の子から再帰的に出力
    try renderChildren(writer, allocator, root, opts.root_path, root.total_size);
}

fn renderChildren(
    writer: anytype,
    allocator: std.mem.Allocator,
    entry: *const types.DirEntry,
    parent_path: []const u8,
    total_size: u64,
) !void {
    for (entry.children) |*child| {
        const pct: f64 = if (total_size > 0)
            @as(f64, @floatFromInt(child.total_size)) / @as(f64, @floatFromInt(total_size)) * 100.0
        else
            0.0;

        // 子へ渡すのは実パス。CSV 用のクォート結果は再帰に使わない。
        const path = try joinChildPath(allocator, parent_path, child.nameSlice());
        defer allocator.free(path);

        try writeCsvField(writer, path);
        try writer.print(",{d},{d},{d},{d:.1}\n", .{
            child.total_size,
            child.file_count,
            child.dir_count,
            pct,
        });

        if (child.children.len > 0) {
            try renderChildren(writer, allocator, child, path, total_size);
        }
    }
}

fn joinChildPath(allocator: std.mem.Allocator, parent_path: []const u8, name: []const u8) ![]u8 {
    if (parent_path.len == 0 or std.mem.eql(u8, parent_path, ".")) {
        return std.fmt.allocPrint(allocator, "./{s}", .{name});
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent_path, name });
}

/// カンマ・引用符を含むフィールドを RFC 4180 でクォートする。
/// 制御文字は先に `?` へ置換する。先頭が `=` `+` `-` `@` の値は `'` を付け、
/// 表計算ソフトの数式として実行されないようにする。
fn writeCsvField(writer: anytype, field: []const u8) !void {
    const guard = formulaPrefix(field);
    const quote = fieldNeedsQuotes(field);
    if (quote) try writer.writeByte('"');
    if (guard) try writer.writeByte('\'');
    if (quote) {
        for (field) |byte| {
            const shown = displayByte(byte);
            if (shown == '"') {
                try writer.writeAll("\"\"");
            } else {
                try writer.writeByte(shown);
            }
        }
        try writer.writeByte('"');
    } else {
        try term_safe.write(writer, field);
    }
}

fn displayByte(byte: u8) u8 {
    return if (term_safe.isControl(byte)) '?' else byte;
}

fn formulaPrefix(field: []const u8) bool {
    if (field.len == 0) return false;
    return switch (displayByte(field[0])) {
        '=', '+', '-', '@' => true,
        else => false,
    };
}

fn fieldNeedsQuotes(field: []const u8) bool {
    for (field) |byte| {
        switch (displayByte(byte)) {
            ',', '"' => return true,
            else => {},
        }
    }
    return false;
}

// ─── tests ───────────────────────────────────────────────────────────────────

test "render: header row present" {
    const root_name = "root";
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 0,
        .file_count = 0,
        .dir_count = 0,
        .children = &.{},
        .depth = 0,
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{});

    const csv = buf.items;
    try std.testing.expect(std.mem.indexOf(u8, csv, "path,size_bytes,files,dirs,percentage") != null);
}

test "render: child entry row is correct" {
    const root_name = "root";
    const child_name = "node_modules";
    const child = types.DirEntry{
        .name = child_name.ptr,
        .name_len = @intCast(child_name.len),
        .total_size = 510_656_512,
        .file_count = 8234,
        .dir_count = 1102,
        .children = &.{},
        .depth = 1,
    };
    var children = [_]types.DirEntry{child};
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 1_270_000_000,
        .file_count = 10000,
        .dir_count = 1200,
        .children = &children,
        .depth = 0,
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{});

    const csv = buf.items;
    // ヘッダーが先頭行
    try std.testing.expect(std.mem.startsWith(u8, csv, "path,size_bytes,files,dirs,percentage\n"));
    // node_modules の行が存在する
    try std.testing.expect(std.mem.indexOf(u8, csv, "node_modules") != null);
    try std.testing.expect(std.mem.indexOf(u8, csv, "510656512") != null);
}

test "render: nested percentage is the share of the root" {
    const grand = testEntry("lib", 100, 2, 0, &.{});
    var grand_children = [_]types.DirEntry{grand};
    const child = testEntry("src", 400, 3, 1, &grand_children);
    var children = [_]types.DirEntry{child};
    const root = testEntry("root", 1000, 4, 2, &children);

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{});

    const expected =
        \\path,size_bytes,files,dirs,percentage
        \\./src,400,3,1,40.0
        \\./src/lib,100,2,0,10.0
        \\
    ;
    // 親比なら lib は 25.0。JSON と同じくルート比にする。
    try std.testing.expectEqualStrings(expected, buf.items);
}

test "render: percentage is computed" {
    const root_name = "root";
    const child_name = "big";
    const child = types.DirEntry{
        .name = child_name.ptr,
        .name_len = @intCast(child_name.len),
        .total_size = 500,
        .file_count = 5,
        .dir_count = 0,
        .children = &.{},
        .depth = 1,
    };
    var children = [_]types.DirEntry{child};
    const root = types.DirEntry{
        .name = root_name.ptr,
        .name_len = @intCast(root_name.len),
        .total_size = 1000,
        .file_count = 10,
        .dir_count = 1,
        .children = &children,
        .depth = 0,
    };

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{});

    const csv = buf.items;
    // 50.0% が含まれる
    try std.testing.expect(std.mem.indexOf(u8, csv, "50.0") != null);
}

fn testEntry(name: []const u8, size: u64, files: u32, dirs: u32, children: []types.DirEntry) types.DirEntry {
    return .{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = size,
        .file_count = files,
        .dir_count = dirs,
        .children = children,
        .depth = 0,
    };
}

test "render: quotes commas and quotes, and replaces control characters" {
    const leaf_name = "d,e";
    const leaf = testEntry(leaf_name, 4, 1, 0, &.{});
    var leaf_children = [_]types.DirEntry{leaf};

    const comma_name = "b,c";
    const comma = testEntry(comma_name, 10, 3, 1, &leaf_children);

    const nl_name = "nl\nline2";
    const quote_name = "say\"hi";
    const quote_start = "\"hi";
    const plain_name = "plain";
    var children = [_]types.DirEntry{
        comma,
        testEntry(nl_name, 5, 1, 0, &.{}),
        testEntry(quote_name, 6, 1, 0, &.{}),
        testEntry(quote_start, 8, 1, 0, &.{}),
        testEntry(plain_name, 1, 2, 0, &.{}),
    };
    const root = testEntry("root", 0, 0, 0, &children);

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{});

    const expected =
        \\path,size_bytes,files,dirs,percentage
        \\"./b,c",10,3,1,0.0
        \\"./b,c/d,e",4,1,0,0.0
        \\./nl?line2,5,1,0,0.0
        \\"./say""hi",6,1,0,0.0
        \\"./""hi",8,1,0,0.0
        \\./plain,1,2,0,0.0
        \\
    ;
    try std.testing.expectEqualStrings(expected, buf.items);
}

test "render: neutralizes fields that spreadsheets would treat as formulas" {
    const plain_name = "a";
    const plain = testEntry(plain_name, 1, 2, 0, &.{});
    const tricky_name = "a\"b,c";
    const tricky = testEntry(tricky_name, 3, 4, 0, &.{});
    var children = [_]types.DirEntry{ plain, tricky };
    const root = testEntry("root", 0, 0, 0, &children);

    const cases = [_]struct { root_path: []const u8, csv: []const u8 }{
        .{
            .root_path = "=cmd",
            .csv =
            \\path,size_bytes,files,dirs,percentage
            \\'=cmd/a,1,2,0,0.0
            \\"'=cmd/a""b,c",3,4,0,0.0
            \\
            ,
        },
        .{
            .root_path = "+cmd",
            .csv =
            \\path,size_bytes,files,dirs,percentage
            \\'+cmd/a,1,2,0,0.0
            \\"'+cmd/a""b,c",3,4,0,0.0
            \\
            ,
        },
        .{
            .root_path = "-cmd",
            .csv =
            \\path,size_bytes,files,dirs,percentage
            \\'-cmd/a,1,2,0,0.0
            \\"'-cmd/a""b,c",3,4,0,0.0
            \\
            ,
        },
        .{
            .root_path = "@cmd",
            .csv =
            \\path,size_bytes,files,dirs,percentage
            \\'@cmd/a,1,2,0,0.0
            \\"'@cmd/a""b,c",3,4,0,0.0
            \\
            ,
        },
        .{
            .root_path = "\t=cmd",
            .csv = "path,size_bytes,files,dirs,percentage\n?=cmd/a,1,2,0,0.0\n\"?=cmd/a\"\"b,c\",3,4,0,0.0\n",
        },
        .{
            .root_path = "\r=cmd",
            .csv = "path,size_bytes,files,dirs,percentage\n?=cmd/a,1,2,0,0.0\n\"?=cmd/a\"\"b,c\",3,4,0,0.0\n",
        },
    };

    for (cases) |case| {
        var buf: std.ArrayList(u8) = .{};
        defer buf.deinit(std.testing.allocator);
        try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{ .root_path = case.root_path });
        try std.testing.expectEqualStrings(case.csv, buf.items);
    }
}

test "render: writes a path longer than the old 4096-byte buffer" {
    const name = "a" ** 5000;
    const child = testEntry(name, 1, 1, 0, &.{});
    var children = [_]types.DirEntry{child};
    const root = testEntry("root", 0, 0, 0, &children);

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{});

    try std.testing.expect(buf.items.len > 4096);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, name) != null);
    try std.testing.expect(std.mem.endsWith(u8, buf.items, ",1,1,0,0.0\n"));
}

test "render: replaces terminal control characters in directory names" {
    const hostile = "esc\x1b[31mRED\x1b[2J\x7fx";
    const child = testEntry(hostile, 1, 1, 0, &.{});
    var children = [_]types.DirEntry{child};
    const root = testEntry("root", 0, 0, 0, &children);

    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(std.testing.allocator);

    try render(buf.writer(std.testing.allocator), std.testing.allocator, &root, .{});

    try std.testing.expect(std.mem.indexOf(u8, buf.items, "./esc?[31mRED?[2J?x") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, buf.items, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, buf.items, 0x7f) == null);
}
