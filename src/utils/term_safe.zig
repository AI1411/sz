const std = @import("std");

/// 端末にそのまま書くと画面消去や表示の偽装になるバイト。
/// C0 制御文字 (0x00-0x1F) と DEL (0x7F)。UTF-8 の上位バイトはそのまま残す。
pub fn isControl(byte: u8) bool {
    return byte < 0x20 or byte == 0x7f;
}

fn displayByte(byte: u8) u8 {
    return if (isControl(byte)) '?' else byte;
}

/// `text` を書き、制御文字は `?` に置き換える。長さは変わらない。
pub fn write(writer: anytype, text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, i| {
        if (isControl(byte)) {
            if (i > start) try writer.writeAll(text[start..i]);
            try writer.writeByte('?');
            start = i + 1;
        }
    }
    if (start < text.len) try writer.writeAll(text[start..]);
}

/// `prefix` + 無害化した `name` + `suffix` を `buf` に書く。
pub fn frame(buf: []u8, prefix: []const u8, name: []const u8, suffix: []const u8) ![]u8 {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();
    try w.writeAll(prefix);
    try write(w, name);
    try w.writeAll(suffix);
    return stream.getWritten();
}

// ─── tests ───────────────────────────────────────────────────────────────────

test "write leaves printable text unchanged" {
    var buf: [64]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    const name = "日本語/dir name";
    try write(stream.writer(), name);
    try std.testing.expectEqualStrings(name, stream.getWritten());
}

test "write replaces C0 controls and DEL" {
    var buf: [64]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try write(stream.writer(), "esc\x1b[31mRED\x1b[2Jx\x00\x1f\x7f");
    try std.testing.expectEqualStrings("esc?[31mRED?[2Jx???", stream.getWritten());
}

test "write keeps space and bytes above DEL" {
    var buf: [8]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try write(stream.writer(), " \x7e\x80");
    try std.testing.expectEqualStrings(" \x7e\x80", stream.getWritten());
}

test "frame wraps a sanitized name" {
    var buf: [80]u8 = undefined;
    const msg = try frame(
        &buf,
        "sz: warning: cannot access '",
        "esc\x1b[2Jx",
        "': permission denied\n",
    );
    try std.testing.expectEqualStrings(
        "sz: warning: cannot access 'esc?[2Jx': permission denied\n",
        msg,
    );
    try std.testing.expect(std.mem.indexOfScalar(u8, msg, 0x1b) == null);
}
