const std = @import("std");

/// `-j` / `--jobs` が作るワーカー数の絶対上限。
pub const max_jobs: u32 = 256;

/// `-j` を省略したときのワーカー数の上限。
/// コア数そのままだと 8 スレッドより CPU 時間が増え、実時間も長くなる。
pub const default_jobs_limit: u32 = 8;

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

/// `cpu` 台で `-j` を省略したときのワーカー数。0 は 1 台。
pub fn defaultThreadCount(cpu: u32) u32 {
    if (cpu == 0) return 1;
    return @min(cpu, default_jobs_limit);
}

/// `null` は min(CPU コア数, `default_jobs_limit`)。
/// 指定値は `clampJobs`。既定の 8 では打ち切らず、CPU 数の 4 倍かつ `max_jobs` まで使える。
pub fn resolveThreadCount(jobs: ?u32) usize {
    if (jobs) |requested| return clampJobs(requested);
    return defaultThreadCount(cpuCount());
}
