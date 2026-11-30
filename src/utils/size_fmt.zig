const std = @import("std");

const Unit = struct {
    threshold: u64,
    divisor: f64,
    suffix: []const u8,
};

const units = [_]Unit{
    .{ .threshold = 1024 * 1024 * 1024 * 1024 * 1024 * 1024, .divisor = 1024.0 * 1024.0 * 1024.0 * 1024.0 * 1024.0 * 1024.0, .suffix = "EB" },
    .{ .threshold = 1024 * 1024 * 1024 * 1024 * 1024, .divisor = 1024.0 * 1024.0 * 1024.0 * 1024.0 * 1024.0, .suffix = "PB" },
    .{ .threshold = 1024 * 1024 * 1024 * 1024, .divisor = 1024.0 * 1024.0 * 1024.0 * 1024.0, .suffix = "TB" },
    .{ .threshold = 1024 * 1024 * 1024, .divisor = 1024.0 * 1024.0 * 1024.0, .suffix = "GB" },
    .{ .threshold = 1024 * 1024, .divisor = 1024.0 * 1024.0, .suffix = "MB" },
    .{ .threshold = 1024, .divisor = 1024.0, .suffix = "KB" },
};

/// サイズ列の幅。最長は `1023.9 KB` の 9 文字。
pub const display_width: usize = 9;

/// バイト数を人間可読な文字列に変換する。
/// buf は結果を格納するバッファ（最低 16 バイト推奨）。
/// 戻り値は buf のスライス。
/// 1024 基準で、小数 1 桁が `1024.0` になる値は次の単位にする。
pub fn fmt(buf: []u8, bytes: u64) []const u8 {
    if (bytes == 0) {
        return std.fmt.bufPrint(buf, "0 B", .{}) catch "0 B";
    }

    inline for (units, 0..) |u, i| {
        if (bytes >= u.threshold) {
            const shown = formatUnit(buf, bytes, u.divisor, u.suffix);
            // 1 桁への丸めで `1024.0 KB` のような繰り上がりが起きる。
            if (i > 0 and std.mem.startsWith(u8, shown, "1024.0 ")) {
                const higher = units[i - 1];
                return formatUnit(buf, bytes, higher.divisor, higher.suffix);
            }
            return shown;
        }
    }

    // bytes < 1024: 整数表示
    return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "B";
}

fn formatUnit(buf: []u8, bytes: u64, divisor: f64, suffix: []const u8) []const u8 {
    const val = @as(f64, @floatFromInt(bytes)) / divisor;
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ val, suffix }) catch suffix;
}

/// 人間可読なサイズ文字列をバイト数に変換する。
/// 例: "100MB" → 104_857_600, "1KB" → 1024, "512" → 512
/// サポート単位: B, KB, MB, GB, TB, PB, EB (大文字小文字区別なし)
/// 不正な入力は error.InvalidFormat を返す。
pub fn parse(s: []const u8) !u64 {
    if (s.len == 0) return error.InvalidFormat;

    // 数値部分と単位部分を分割
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) : (i += 1) {}

    if (i == 0) return error.InvalidFormat;

    const num_str = s[0..i];
    const unit_str = std.mem.trimLeft(u8, s[i..], " \t");

    // 数値をパース（整数のみ対応）
    const num = std.fmt.parseUnsigned(u64, num_str, 10) catch return error.InvalidFormat;

    if (unit_str.len == 0) {
        // 単位なし → バイトとして扱う
        return num;
    }

    // 単位を大文字に正規化して比較
    var unit_upper: [4]u8 = undefined;
    if (unit_str.len > unit_upper.len) return error.InvalidFormat;
    for (unit_str, 0..) |c, j| {
        unit_upper[j] = std.ascii.toUpper(c);
    }
    const unit_norm = unit_upper[0..unit_str.len];

    if (std.mem.eql(u8, unit_norm, "B")) {
        return num;
    } else if (std.mem.eql(u8, unit_norm, "KB")) {
        return std.math.mul(u64, num, 1024) catch return error.InvalidFormat;
    } else if (std.mem.eql(u8, unit_norm, "MB")) {
        return std.math.mul(u64, num, 1024 * 1024) catch return error.InvalidFormat;
    } else if (std.mem.eql(u8, unit_norm, "GB")) {
        return std.math.mul(u64, num, 1024 * 1024 * 1024) catch return error.InvalidFormat;
    } else if (std.mem.eql(u8, unit_norm, "TB")) {
        return std.math.mul(u64, num, 1024 * 1024 * 1024 * 1024) catch return error.InvalidFormat;
    } else if (std.mem.eql(u8, unit_norm, "PB")) {
        return std.math.mul(u64, num, 1024 * 1024 * 1024 * 1024 * 1024) catch return error.InvalidFormat;
    } else if (std.mem.eql(u8, unit_norm, "EB")) {
        return std.math.mul(u64, num, 1024 * 1024 * 1024 * 1024 * 1024 * 1024) catch return error.InvalidFormat;
    } else {
        return error.InvalidFormat;
    }
}

// ─── tests ───────────────────────────────────────────────────────────────────

test "fmt: 0 bytes" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0 B", fmt(&buf, 0));
}

test "fmt: bytes range" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1 B", fmt(&buf, 1));
    try std.testing.expectEqualStrings("123 B", fmt(&buf, 123));
    try std.testing.expectEqualStrings("1023 B", fmt(&buf, 1023));
}

test "fmt: kilobytes" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1.0 KB", fmt(&buf, 1024));
    try std.testing.expectEqualStrings("1.2 KB", fmt(&buf, 1234));
    try std.testing.expectEqualStrings("10.0 KB", fmt(&buf, 10240));
}

test "fmt: megabytes" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1.2 MB", fmt(&buf, 1_234_567));
    try std.testing.expectEqualStrings("1.0 MB", fmt(&buf, 1024 * 1024));
}

test "fmt: gigabytes" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1.0 GB", fmt(&buf, 1024 * 1024 * 1024));
}

test "fmt: terabytes" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1.0 TB", fmt(&buf, 1024 * 1024 * 1024 * 1024));
}

test "fmt: petabytes and exabytes" {
    var buf: [32]u8 = undefined;
    const one_pb: u64 = 1024 * 1024 * 1024 * 1024 * 1024;
    const one_eb: u64 = one_pb * 1024;
    try std.testing.expectEqualStrings("1.0 PB", fmt(&buf, one_pb));
    try std.testing.expectEqualStrings("1.5 PB", fmt(&buf, one_pb + one_pb / 2));
    try std.testing.expectEqualStrings("1.0 EB", fmt(&buf, one_eb));
    try std.testing.expectEqualStrings("1.0 PB", fmt(&buf, one_pb - 1));
}

test "fmt: rounding to 1024 promotes to the next unit" {
    var buf: [32]u8 = undefined;
    // 1023.95 KB は小数 1 桁で 1024.0 KB になる。次の単位で 1.0 MB と出す。
    try std.testing.expectEqualStrings("1023.9 KB", fmt(&buf, 1_048_474));
    try std.testing.expectEqualStrings("1.0 MB", fmt(&buf, 1_048_525));
    try std.testing.expectEqualStrings("1.0 MB", fmt(&buf, 1024 * 1024 - 1));
}

test "parse: bytes only (no unit)" {
    try std.testing.expectEqual(@as(u64, 0), try parse("0"));
    try std.testing.expectEqual(@as(u64, 512), try parse("512"));
    try std.testing.expectEqual(@as(u64, 1024), try parse("1024"));
}

test "parse: B unit" {
    try std.testing.expectEqual(@as(u64, 100), try parse("100B"));
    try std.testing.expectEqual(@as(u64, 100), try parse("100b"));
}

test "parse: KB unit" {
    try std.testing.expectEqual(@as(u64, 1024), try parse("1KB"));
    try std.testing.expectEqual(@as(u64, 1024), try parse("1kb"));
    try std.testing.expectEqual(@as(u64, 10 * 1024), try parse("10KB"));
}

test "parse: MB unit" {
    try std.testing.expectEqual(@as(u64, 104_857_600), try parse("100MB"));
    try std.testing.expectEqual(@as(u64, 104_857_600), try parse("100mb"));
    try std.testing.expectEqual(@as(u64, 1024 * 1024), try parse("1MB"));
}

test "parse: GB unit" {
    try std.testing.expectEqual(@as(u64, 1024 * 1024 * 1024), try parse("1GB"));
    try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024 * 1024), try parse("2gb"));
}

test "parse: TB unit" {
    try std.testing.expectEqual(@as(u64, 1024 * 1024 * 1024 * 1024), try parse("1TB"));
    try std.testing.expectEqual(@as(u64, 1024 * 1024 * 1024 * 1024), try parse("1tb"));
}

test "parse: PB and EB units" {
    const one_pb: u64 = 1024 * 1024 * 1024 * 1024 * 1024;
    const one_eb: u64 = one_pb * 1024;
    try std.testing.expectEqual(one_pb, try parse("1PB"));
    try std.testing.expectEqual(one_pb, try parse("1pb"));
    try std.testing.expectEqual(one_eb, try parse("1EB"));
    try std.testing.expectEqual(one_eb, try parse("1eb"));
    try std.testing.expectEqual(one_eb * 15, try parse("15EB"));
    try std.testing.expectError(error.InvalidFormat, parse("16EB"));
}

test "parse: invalid format" {
    try std.testing.expectError(error.InvalidFormat, parse(""));
    try std.testing.expectError(error.InvalidFormat, parse("abc"));
    try std.testing.expectError(error.InvalidFormat, parse("100XB"));
    try std.testing.expectError(error.InvalidFormat, parse("100ZZ"));
}

test "parse: multiplication overflow is invalid" {
    // 数値自体は u64 に収まるが、単位の乗算で溢れる。
    // ReleaseFast でもラップした値を返さず InvalidFormat にする。
    try std.testing.expectError(error.InvalidFormat, parse("99999999999TB"));
    try std.testing.expectError(error.InvalidFormat, parse("99999999999tb"));
    try std.testing.expectError(error.InvalidFormat, parse("16777216TB"));
    try std.testing.expectError(error.InvalidFormat, parse("17179869184GB"));
    try std.testing.expectError(error.InvalidFormat, parse("17592186044416MB"));
    try std.testing.expectError(error.InvalidFormat, parse("18014398509481984KB"));

    // 換算後も u64 に収まる最大値はそのまま通る。
    const one_tb: u64 = 1024 * 1024 * 1024 * 1024;
    try std.testing.expectEqual(one_tb * 16_777_215, try parse("16777215TB"));
    const one_gb: u64 = 1024 * 1024 * 1024;
    try std.testing.expectEqual(one_gb * 17_179_869_183, try parse("17179869183GB"));
    const one_mb: u64 = 1024 * 1024;
    try std.testing.expectEqual(one_mb * 17_592_186_044_415, try parse("17592186044415MB"));
    const one_kb: u64 = 1024;
    try std.testing.expectEqual(one_kb * 18_014_398_509_481_983, try parse("18014398509481983KB"));
}
