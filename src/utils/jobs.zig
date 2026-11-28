const std = @import("std");

/// `-j` / `--jobs` が作るワーカー数の絶対上限。
pub const max_jobs: u32 = 256;

fn cpuCount() u32 {
    const n = std.Thread.getCpuCount() catch 1;
    if (n == 0) return 1;
    const max_u32: usize = std.math.maxInt(u32);
    if (n > max_u32) return std.math.maxInt(u32);
    return @intCast(n);
}

/// 明示指定の上限。CPU 数の 4 倍で、かつ `max_jobs` を超えない。
pub fn jobsCap() u32 {
    const cpu = cpuCount();
    if (cpu > max_jobs / 4) return max_jobs;
    return cpu * 4;
}

/// `0` は 1 台、上限を超える値は `jobsCap` に収める。
pub fn clampJobs(requested: u32) u32 {
    const cap = jobsCap();
    if (requested == 0) return 1;
    return @min(requested, cap);
}

/// `null` は CPU コア数（`max_jobs` 以下）。指定があれば `clampJobs`。
pub fn resolveThreadCount(jobs: ?u32) usize {
    if (jobs) |requested| return clampJobs(requested);
    return @min(cpuCount(), max_jobs);
}
