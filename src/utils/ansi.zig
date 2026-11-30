const std = @import("std");
const term_safe = @import("term_safe");

pub const reset = "\x1b[0m";
pub const bold = "\x1b[1m";
pub const dir = "\x1b[1;34m";
pub const file_default = "";
pub const bar_filled = "\x1b[32m";
pub const bar_empty = "\x1b[90m";
pub const size_color = "\x1b[33m";
pub const percent_color = "\x1b[36m";

/// `--color` の値。省略時は auto。
pub const ColorChoice = enum { auto, always, never };

pub fn isTty(fd: std.posix.fd_t) bool {
    return std.posix.isatty(fd);
}

/// `NO_COLOR` は存在し、かつ空でないときだけ色を消す。
/// https://no-color.org/
pub fn noColorActive(value: ?[]const u8) bool {
    const text = value orelse return false;
    return text.len != 0;
}

/// auto は標準出力が端末で、かつ NO_COLOR が無効なときだけ色を付ける。
/// always はパイプでも NO_COLOR でも色を付ける。never は消す。
pub fn shouldColor(choice: ColorChoice, stdout_is_tty: bool, no_color: bool) bool {
    return switch (choice) {
        .always => true,
        .never => false,
        .auto => stdout_is_tty and !no_color,
    };
}

/// 今のプロセスの標準出力と環境変数から、色を付けるかを決める。
pub fn colorEnabled(choice: ColorChoice) bool {
    return shouldColor(choice, isTty(1), noColorActive(std.posix.getenv("NO_COLOR")));
}

/// `text` を幅 `width` まで左に空白で揃え、そのあと色を付ける。
/// 色のバイトは幅に含めない。
pub fn writePadded(writer: anytype, text: []const u8, width: usize, color: []const u8, use_color: bool) !void {
    var pad: usize = 0;
    if (text.len < width) pad = width - text.len;
    while (pad > 0) : (pad -= 1) try writer.writeByte(' ');
    try writePaint(writer, color, text, use_color);
}

pub fn writePaint(writer: anytype, color: []const u8, text: []const u8, use_color: bool) !void {
    const paint = use_color and color.len != 0;
    if (paint) try writer.writeAll(color);
    try writer.writeAll(text);
    if (paint) try writer.writeAll(reset);
}

/// ディレクトリ名を書く。制御文字は `?` にし、色を付けるときだけ ANSI で包む。
pub fn writeDir(writer: anytype, name: []const u8, use_color: bool) !void {
    if (use_color) try writer.writeAll(dir);
    try term_safe.write(writer, name);
    if (use_color) try writer.writeAll(reset);
}

pub fn colorizeDir(buf: []u8, name: []const u8, use_color: bool) []const u8 {
    if (!use_color) return name;
    const result = std.fmt.bufPrint(buf, "{s}{s}{s}", .{ dir, name, reset }) catch return name;
    return result;
}

pub fn colorizeFile(buf: []u8, name: []const u8, use_color: bool) []const u8 {
    if (!use_color) return name;
    _ = buf;
    return name;
}

test "isTty returns bool" {
    const stdout_fd: std.posix.fd_t = 1;
    const result = isTty(stdout_fd);
    try std.testing.expect(result == true or result == false);
}

test "colorizeDir without color returns name unchanged" {
    var buf: [256]u8 = undefined;
    const name = "mydir";
    const result = colorizeDir(&buf, name, false);
    try std.testing.expectEqualStrings(name, result);
}

test "colorizeDir with color wraps name in ANSI codes" {
    var buf: [256]u8 = undefined;
    const name = "mydir";
    const result = colorizeDir(&buf, name, true);
    try std.testing.expectEqualStrings("\x1b[1;34mmydir\x1b[0m", result);
}

test "colorizeFile without color returns name unchanged" {
    var buf: [256]u8 = undefined;
    const name = "myfile.txt";
    const result = colorizeFile(&buf, name, false);
    try std.testing.expectEqualStrings(name, result);
}

test "colorizeFile with color returns name unchanged (file_default is empty)" {
    var buf: [256]u8 = undefined;
    const name = "myfile.txt";
    const result = colorizeFile(&buf, name, true);
    try std.testing.expectEqualStrings(name, result);
}

test "NO_COLOR is active only when set to a non-empty value" {
    try std.testing.expect(!noColorActive(null));
    try std.testing.expect(!noColorActive(""));
    try std.testing.expect(noColorActive("1"));
    try std.testing.expect(noColorActive("0"));
}

test "auto colors only a TTY without NO_COLOR" {
    try std.testing.expect(shouldColor(.auto, true, false));
    try std.testing.expect(!shouldColor(.auto, false, false));
    try std.testing.expect(!shouldColor(.auto, true, true));
    try std.testing.expect(!shouldColor(.auto, false, true));
    try std.testing.expect(!shouldColor(.never, true, false));
    try std.testing.expect(shouldColor(.always, false, true));
}

test "writeDir colors a sanitized directory name" {
    var buf: [64]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try writeDir(stream.writer(), "esc\x1b[31mRED", true);
    try std.testing.expectEqualStrings(dir ++ "esc?[31mRED" ++ reset, stream.getWritten());
}

test "writePadded keeps padding outside the color bytes" {
    var buf: [64]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try writePadded(stream.writer(), "1.0 KB", 7, size_color, true);
    try std.testing.expectEqualStrings(" " ++ size_color ++ "1.0 KB" ++ reset, stream.getWritten());
}
