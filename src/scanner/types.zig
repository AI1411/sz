const std = @import("std");

/// スキャン結果を保持するノード型。
/// dev / ino は、開いたディレクトリの識別子。削除が別の実体を消さないために使う。
pub const DirEntry = struct {
    name: [*]const u8,
    name_len: u16,
    total_size: u64,
    file_count: u32,
    dir_count: u32,
    children: []DirEntry,
    /// ディレクトリツリーの深さ。最大255階層を上限とする（u8: 0-255）。
    /// CLIの --depth 引数（u32）からこのフィールドへ代入する際は clamp が必要。
    depth: u8,
    /// 配下ファイルの最大更新時刻（Unix エポック秒）。--older はこの値で判定する。
    /// ディレクトリ自身の mtime ではない。0 は不明で、古いとは判定しない。
    mtime: i64 = 0,
    /// スキャン時に開いたディレクトリの dev。削除前に同じ実体か確認する。
    dev: u64 = 0,
    /// スキャン時に開いたディレクトリの inode。
    ino: u64 = 0,
    git_root: bool = false,

    /// name フィールドから Zig スライスとして名前を取得する。
    pub fn nameSlice(self: *const DirEntry) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// dev_t は macOS で符号付き、Linux で符号なし。ビットを保ったまま u64 にする。
pub fn devToU64(dev: std.posix.dev_t) u64 {
    return switch (@typeInfo(std.posix.dev_t)) {
        .int => |info| switch (info.signedness) {
            .signed => @bitCast(@as(i64, dev)),
            .unsigned => @as(u64, dev),
        },
        else => @compileError("posix.dev_t is not an integer"),
    };
}

/// inode 番号を u64 にする。削除前の同一性確認に使う。
pub fn inoToU64(ino: std.posix.ino_t) u64 {
    return switch (@typeInfo(std.posix.ino_t)) {
        .int => |info| switch (info.signedness) {
            .signed => @bitCast(@as(i64, ino)),
            .unsigned => @intCast(ino),
        },
        else => @compileError("posix.ino_t is not an integer"),
    };
}

/// スキャン全体の結果を保持する型。
/// メモリ管理は呼び出し側の ArenaAllocator で行う（arena.deinit() で一括解放）。
pub const ScanResult = struct {
    root: DirEntry,
    /// 権限エラー（EACCES → AccessDenied、EPERM → PermissionDenied）の件数。
    perm_errors: u32 = 0,
    /// 権限以外の理由で読み取れず、結果が不完全になったパスの件数。
    skip_errors: u32 = 0,
};

test "DirEntry nameSlice" {
    const name = "hello";
    const entry = DirEntry{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = 1024,
        .file_count = 3,
        .dir_count = 1,
        .children = &.{},
        .depth = 0,
    };
    try std.testing.expectEqualStrings("hello", entry.nameSlice());
}

test "DirEntry size" {
    // 識別子 (dev, ino) を足したあとのサイズ。削除前の同一性確認に使う。
    const size = @sizeOf(DirEntry);
    try std.testing.expectEqual(@as(usize, 72), size);
}

test "DirEntry mtime default" {
    const name = "dir";
    const entry = DirEntry{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = 0,
        .file_count = 0,
        .dir_count = 0,
        .children = &.{},
        .depth = 0,
    };
    try std.testing.expectEqual(@as(i64, 0), entry.mtime);
}
