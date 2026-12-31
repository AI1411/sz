const std = @import("std");
const jobs_limit = @import("jobs");
const size_fmt = @import("size_fmt");
const ansi = @import("ansi");
const preset_mod = @import("preset");

pub const Preset = preset_mod.Preset;

/// --exclude / --only に指定できる最大パターン数。超えたらエラーにする。
pub const MAX_PATTERNS: usize = 32;

const Paths = struct {
    items: [64][]const u8 = undefined,
    len: usize = 0,
};

pub const Output = union(enum) {
    tree,
    quiet,
    compare: []const u8,
    save: []const u8,
    budget: []const u8,
    json,
    csv,
    interactive,
    flat,
    duplicates,
    files,
    cache,
    ext,
    project,
    multiple,
};

pub const Args = struct {
    paths: Paths = .{},
    output: Output,
    growth_limit: ?u64 = null,
    path: []const u8,
    depth: u32,
    top: u32,
    /// 並列ワーカー数。null = min(CPU コア数, 8)
    jobs: ?u32,
    help: bool,
    version: bool,
    /// --follow-links: シンボリックリンクを追跡
    follow_links: bool,
    /// --cross-mount: マウントポイントを越える
    cross_mount: bool,
    min_size: ?u64,
    max_size: ?u64,
    /// --min: 最小サイズ文字列（例: "100MB"）。null = フィルタなし
    min_size_str: ?[]const u8,
    /// --max: 最大サイズ文字列
    max_size_str: ?[]const u8,
    /// --preset
    preset: ?Preset,
    /// --apparent: 見かけのサイズ (st_size) を使用する（デフォルト: ディスク使用量）
    apparent: bool,
    /// --older <Nd>: 配下ファイルの最大更新時刻が N 日より前のエントリのみ表示（例: "30d"）
    older_str: ?[]const u8,
    /// --assert-max <SIZE>: 指定サイズを超えた場合は exit 1 を返す
    assert_max: ?u64,
    /// -1, --one-level: 1階層のみ表示（du -sh * 相当、--depth 1 と同等）
    one_level: bool,
    /// --color: auto（既定）は端末かつ NO_COLOR が無効なときだけ色を付ける
    color: ansi.ColorChoice,
    /// --exclude パターンバッファ
    exclude_buf: [MAX_PATTERNS][]const u8,
    exclude_count: u8,
    /// --only パターンバッファ
    only_buf: [MAX_PATTERNS][]const u8,
    only_count: u8,

    pub fn excludePatterns(self: *const Args) []const []const u8 {
        return self.exclude_buf[0..self.exclude_count];
    }

    pub fn onlyPatterns(self: *const Args) []const []const u8 {
        return self.only_buf[0..self.only_count];
    }
};

const default_path = ".";
const default_depth: u32 = 3;
const default_top: u32 = 10;

/// パターンを 1 つ追加する。上限を超えたら error.InvalidArgument。
pub fn pushPattern(option: []const u8, buf: [][]const u8, count: *u8, pattern: []const u8) !void {
    if (count.* >= @as(u8, @intCast(buf.len))) {
        std.debug.print("error: too many {s} patterns (max {d})\n", .{ option, buf.len });
        return error.InvalidArgument;
    }
    buf[count.*] = pattern;
    count.* += 1;
}

/// カンマ区切りパターン文字列をバッファに追加する。
/// 空要素は読み飛ばす。上限を超えたら error.InvalidArgument。
fn addPatterns(option: []const u8, buf: [][]const u8, count: *u8, pattern: []const u8) !void {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= pattern.len) : (i += 1) {
        if (i == pattern.len or pattern[i] == ',') {
            const seg = pattern[start..i];
            if (seg.len > 0) try pushPattern(option, buf, count, seg);
            start = i + 1;
        }
    }
}

const LongOption = struct {
    name: []const u8,
    value: ?[]const u8,
};

/// `--name=value` を名前と値に分ける。`=` が無ければ値は null。
fn splitLongOption(arg: []const u8) LongOption {
    var i: usize = 2;
    while (i < arg.len) : (i += 1) {
        if (arg[i] == '=') {
            return .{ .name = arg[0..i], .value = arg[i + 1 ..] };
        }
    }
    return .{ .name = arg, .value = null };
}

fn optionValue(argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8, requirement: []const u8) ![]const u8 {
    if (inline_value) |value| return value;
    index.* += 1;
    if (index.* >= argv.len) {
        std.debug.print("error: {s} requires a {s}\n", .{ option, requirement });
        return error.InvalidArgument;
    }
    return argv[index.*];
}

fn rejectInlineValue(option: []const u8, inline_value: ?[]const u8) !void {
    if (inline_value != null) {
        std.debug.print("error: option '{s}' does not take a value\n", .{option});
        return error.InvalidArgument;
    }
}

fn rejectDuplicate(option: []const u8) !void {
    std.debug.print("error: option '{s}' specified more than once\n", .{option});
    return error.InvalidArgument;
}

const Parser = struct {
    path: []const u8 = default_path,
    paths: Paths = .{},
    budget: ?[]const u8 = null,
    duplicates: bool = false,
    files: bool = false,
    group_by: ?Output = null,
    growth_limit: ?u64 = null,
    depth: u32 = default_depth,
    depth_set: bool = false,
    top: u32 = default_top,
    top_set: bool = false,
    jobs: ?u32 = null,
    help: bool = false,
    version: bool = false,
    flat: bool = false,
    follow_links: bool = false,
    cross_mount: bool = false,
    min_size_str: ?[]const u8 = null,
    max_size_str: ?[]const u8 = null,
    preset: ?Preset = null,
    json: bool = false,
    csv: bool = false,
    save_path: ?[]const u8 = null,
    apparent: bool = false,
    older_str: ?[]const u8 = null,
    assert_max_str: ?[]const u8 = null,
    compare_path: ?[]const u8 = null,
    one_level: bool = false,
    interactive: bool = false,
    color: ansi.ColorChoice = .auto,
    color_set: bool = false,
    exclude_buf: [MAX_PATTERNS][]const u8 = undefined,
    exclude_count: u8 = 0,
    only_buf: [MAX_PATTERNS][]const u8 = undefined,
    only_count: u8 = 0,

    fn takePath(self: *Parser, arg: []const u8) !void {
        if (self.paths.len == self.paths.items.len) {
            std.debug.print("error: too many path arguments (maximum 64)\n", .{});
            return error.InvalidArgument;
        }
        if (self.paths.len == 0) self.path = arg;
        self.paths.items[self.paths.len] = arg;
        self.paths.len += 1;
    }

    fn takeDepth(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        if (self.depth_set) return rejectDuplicate("--depth");
        self.depth_set = true;
        const value = try optionValue(argv, index, option, inline_value, "numeric argument");
        self.depth = std.fmt.parseInt(u32, value, 10) catch {
            std.debug.print("error: invalid depth value '{s}'\n", .{value});
            return error.InvalidArgument;
        };
    }

    fn takeTop(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        if (self.top_set) return rejectDuplicate("--top");
        self.top_set = true;
        const value = try optionValue(argv, index, option, inline_value, "numeric argument");
        self.top = std.fmt.parseInt(u32, value, 10) catch {
            std.debug.print("error: invalid top value '{s}'\n", .{value});
            return error.InvalidArgument;
        };
    }

    fn takeJobs(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        if (self.jobs != null) return rejectDuplicate("--jobs");
        const value = try optionValue(argv, index, option, inline_value, "numeric argument");
        const requested = std.fmt.parseInt(u32, value, 10) catch {
            std.debug.print("error: invalid jobs value '{s}'\n", .{value});
            return error.InvalidArgument;
        };
        const clamped = jobs_limit.clampJobs(requested);
        if (clamped != requested) {
            std.debug.print(
                "warning: jobs value {d} is outside 1..{d}; using {d}\n",
                .{ requested, jobs_limit.jobsCap(), clamped },
            );
        }
        self.jobs = clamped;
    }

    fn takeExclude(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        const value = try optionValue(argv, index, option, inline_value, "pattern argument");
        try addPatterns("--exclude", &self.exclude_buf, &self.exclude_count, value);
    }

    fn takeOnly(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        const value = try optionValue(argv, index, option, inline_value, "pattern argument");
        try addPatterns("--only", &self.only_buf, &self.only_count, value);
    }

    fn takeMin(self: *Parser, argv: []const []const u8, index: *usize, display: []const u8, inline_value: ?[]const u8) !void {
        if (self.min_size_str != null) return rejectDuplicate("--min");
        self.min_size_str = try optionValue(argv, index, display, inline_value, "size argument");
    }

    fn takeMax(self: *Parser, argv: []const []const u8, index: *usize, display: []const u8, inline_value: ?[]const u8) !void {
        if (self.max_size_str != null) return rejectDuplicate("--max");
        self.max_size_str = try optionValue(argv, index, display, inline_value, "size argument");
    }

    fn takePreset(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        if (self.preset != null) return rejectDuplicate("--preset");
        const name = try optionValue(argv, index, option, inline_value, "preset name (dev, media, logs)");
        self.preset = preset_mod.parse(name) orelse {
            std.debug.print("error: unknown preset '{s}' (available: dev, media, logs)\n", .{name});
            return error.InvalidArgument;
        };
    }

    fn takeSave(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        if (self.save_path != null) return rejectDuplicate("--save");
        self.save_path = try optionValue(argv, index, option, inline_value, "file path argument");
    }

    fn takeOlder(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        if (self.older_str != null) return rejectDuplicate("--older");
        self.older_str = try optionValue(argv, index, option, inline_value, "day argument (e.g. 30d)");
    }

    fn takeAssertMax(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        if (self.assert_max_str != null) return rejectDuplicate("--assert-max");
        self.assert_max_str = try optionValue(argv, index, option, inline_value, "size argument");
    }

    fn takeCompare(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        if (self.compare_path != null) return rejectDuplicate("--compare");
        self.compare_path = try optionValue(argv, index, option, inline_value, "file path argument");
    }

    fn takeColor(self: *Parser, argv: []const []const u8, index: *usize, option: []const u8, inline_value: ?[]const u8) !void {
        if (self.color_set) return rejectDuplicate("--color");
        self.color_set = true;
        const value = try optionValue(argv, index, option, inline_value, "color mode (auto, always, never)");
        if (std.mem.eql(u8, value, "auto")) {
            self.color = .auto;
        } else if (std.mem.eql(u8, value, "always")) {
            self.color = .always;
        } else if (std.mem.eql(u8, value, "never")) {
            self.color = .never;
        } else {
            std.debug.print("error: invalid color value '{s}' (expected auto, always, or never)\n", .{value});
            return error.InvalidArgument;
        }
    }

    fn takeFlag(option: []const u8, inline_value: ?[]const u8, slot: *bool) !void {
        try rejectInlineValue(option, inline_value);
        slot.* = true;
    }

    /// `-Lx` のような結合と、`-d2` のように値を密着させた短縮オプション。
    /// 値を取るオプションは、残りを値として消費する。
    fn parseShorts(self: *Parser, argv: []const []const u8, index: *usize, arg: []const u8) !void {
        var k: usize = 1;
        while (k < arg.len) : (k += 1) {
            const c = arg[k];
            switch (c) {
                'd', 't', 'j', 'm', 'M' => {
                    const attached = arg[k + 1 ..];
                    const inline_value: ?[]const u8 = if (attached.len > 0) attached else null;
                    var shown: [2]u8 = .{ '-', c };
                    const option = shown[0..];
                    switch (c) {
                        'd' => try self.takeDepth(argv, index, option, inline_value),
                        't' => try self.takeTop(argv, index, option, inline_value),
                        'j' => try self.takeJobs(argv, index, option, inline_value),
                        'm' => try self.takeMin(argv, index, option, inline_value),
                        'M' => try self.takeMax(argv, index, option, inline_value),
                        else => unreachable,
                    }
                    return;
                },
                '1' => {
                    self.one_level = true;
                },
                'i' => {
                    self.interactive = true;
                },
                'h' => {
                    self.help = true;
                },
                'V' => {
                    self.version = true;
                },
                'L' => {
                    self.follow_links = true;
                },
                'x' => {
                    self.cross_mount = true;
                },
                else => {
                    var shown: [2]u8 = .{ '-', c };
                    std.debug.print("error: unknown option '{s}'\n", .{shown[0..]});
                    return error.InvalidArgument;
                },
            }
        }
    }

    fn parseLong(self: *Parser, argv: []const []const u8, index: *usize, arg: []const u8) !void {
        const parts = splitLongOption(arg);
        const name = parts.name;
        const inline_value = parts.value;

        if (std.mem.eql(u8, name, "--depth")) {
            try self.takeDepth(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--top")) {
            try self.takeTop(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--jobs")) {
            try self.takeJobs(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--exclude")) {
            try self.takeExclude(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--only")) {
            try self.takeOnly(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--min")) {
            try self.takeMin(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--max")) {
            try self.takeMax(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--preset")) {
            try self.takePreset(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--json")) {
            try takeFlag(name, inline_value, &self.json);
        } else if (std.mem.eql(u8, name, "--csv")) {
            try takeFlag(name, inline_value, &self.csv);
        } else if (std.mem.eql(u8, name, "--budget")) {
            if (self.budget != null) return rejectDuplicate(name);
            self.budget = try optionValue(argv, index, name, inline_value, "JSON file");
        } else if (std.mem.eql(u8, name, "--save")) {
            try self.takeSave(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--apparent")) {
            try takeFlag(name, inline_value, &self.apparent);
        } else if (std.mem.eql(u8, name, "--older")) {
            try self.takeOlder(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--assert-max")) {
            try self.takeAssertMax(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--duplicates")) {
            try takeFlag(name, inline_value, &self.duplicates);
        } else if (std.mem.eql(u8, name, "--files")) {
            try takeFlag(name, inline_value, &self.files);
        } else if (std.mem.eql(u8, name, "--group-by")) {
            if (self.group_by != null) return rejectDuplicate(name);
            const group = try optionValue(argv, index, name, inline_value, "group name");
            const mode = std.meta.stringToEnum(enum { cache, ext, project }, group) orelse {
                std.debug.print("error: --group-by expects cache, ext or project\n", .{});
                return error.InvalidArgument;
            };
            self.group_by = switch (mode) {
                .cache => .cache,
                .ext => .ext,
                .project => .project,
            };
        } else if (std.mem.eql(u8, name, "--assert-growth")) {
            if (self.growth_limit != null) return rejectDuplicate(name);
            const value = try optionValue(argv, index, name, inline_value, "size argument");
            self.growth_limit = size_fmt.parse(value) catch {
                std.debug.print("error: invalid growth limit '{s}'\n", .{value});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, name, "--compare")) {
            try self.takeCompare(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--one-level")) {
            try takeFlag(name, inline_value, &self.one_level);
        } else if (std.mem.eql(u8, name, "--interactive")) {
            try takeFlag(name, inline_value, &self.interactive);
        } else if (std.mem.eql(u8, name, "--color")) {
            try self.takeColor(argv, index, name, inline_value);
        } else if (std.mem.eql(u8, name, "--flat")) {
            try takeFlag(name, inline_value, &self.flat);
        } else if (std.mem.eql(u8, name, "--follow-links")) {
            try takeFlag(name, inline_value, &self.follow_links);
        } else if (std.mem.eql(u8, name, "--cross-mount")) {
            try takeFlag(name, inline_value, &self.cross_mount);
        } else if (std.mem.eql(u8, name, "--help")) {
            try takeFlag(name, inline_value, &self.help);
        } else if (std.mem.eql(u8, name, "--version")) {
            try takeFlag(name, inline_value, &self.version);
        } else {
            std.debug.print("error: unknown option '{s}'\n", .{name});
            return error.InvalidArgument;
        }
    }

    fn toArgs(self: Parser) !Args {
        // --help / --version は他の指定を見ずに表示する。
        const validate = !self.help and !self.version;
        if (validate and self.growth_limit != null and self.compare_path == null) {
            std.debug.print("error: --assert-growth requires --compare\n", .{});
            return error.InvalidArgument;
        }

        return Args{
            .path = self.path,
            .paths = self.paths,
            .output = if (validate) try resolveOutput(&.{
                .{ .name = "--compare", .mode = if (self.compare_path) |path| .{ .compare = path } else null },
                .{ .name = "--save", .mode = if (self.save_path) |path| .{ .save = path } else null },
                .{ .name = "--budget", .mode = if (self.budget) |path| .{ .budget = path } else null },
                .{ .name = "--json", .mode = if (self.json) .json else null },
                .{ .name = "--csv", .mode = if (self.csv) .csv else null },
                .{ .name = "--interactive", .mode = if (self.interactive) .interactive else null },
                .{ .name = "--flat", .mode = if (self.flat) .flat else null },
                .{ .name = "--duplicates", .mode = if (self.duplicates) .duplicates else null },
                .{ .name = "--files", .mode = if (self.files) .files else null },
                .{ .name = "--group-by", .mode = self.group_by },
                .{ .name = "multiple paths", .mode = if (self.paths.len > 1) .multiple else null },
            }, if (self.assert_max_str != null) .quiet else .tree) else .tree,
            .min_size = if (validate) try parseSize(self.min_size_str) else null,
            .max_size = if (validate) try parseSize(self.max_size_str) else null,
            .assert_max = if (validate) try parseSize(self.assert_max_str) else null,
            .growth_limit = self.growth_limit,
            .depth = self.depth,
            .top = self.top,
            .jobs = self.jobs,
            .help = self.help,
            .version = self.version,
            .follow_links = self.follow_links,
            .cross_mount = self.cross_mount,
            .min_size_str = self.min_size_str,
            .max_size_str = self.max_size_str,
            .preset = self.preset,
            .apparent = self.apparent,
            .older_str = self.older_str,
            .one_level = self.one_level,
            .color = self.color,
            .exclude_buf = self.exclude_buf,
            .exclude_count = self.exclude_count,
            .only_buf = self.only_buf,
            .only_count = self.only_count,
        };
    }
};

/// `--name=value`、短縮オプションの結合（`-Lx`）、値の密着（`-d2`）、
/// `--` 以降をパスとして扱う。
fn parseCore(argv: []const []const u8) !Args {
    var parser = Parser{};
    var end_opts = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (end_opts) {
            try parser.takePath(arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            end_opts = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-")) {
            std.debug.print("error: unknown option '-'\n", .{});
            return error.InvalidArgument;
        }
        if (std.mem.startsWith(u8, arg, "--")) {
            try parser.parseLong(argv, &i, arg);
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') {
            try parser.parseShorts(argv, &i, arg);
            continue;
        }
        try parser.takePath(arg);
    }
    return parser.toArgs();
}

pub fn parse(allocator: std.mem.Allocator) !Args {
    const argv = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, argv);

    const rest: []const []const u8 = blk: {
        const n = if (argv.len > 1) argv.len - 1 else 0;
        const buf = try allocator.alloc([]const u8, n);
        for (0..n) |k| buf[k] = argv[k + 1];
        break :blk buf;
    };
    defer allocator.free(rest);

    var result = try parseCore(rest);

    // argv は defer で解放されるので、借用スライスをすべて複製する
    for (result.paths.items[0..result.paths.len]) |*path| {
        path.* = try allocator.dupe(u8, path.*);
    }
    if (result.paths.len > 0) result.path = result.paths.items[0];
    for (0..result.exclude_count) |k| {
        result.exclude_buf[k] = try allocator.dupe(u8, result.exclude_buf[k]);
    }
    for (0..result.only_count) |k| {
        result.only_buf[k] = try allocator.dupe(u8, result.only_buf[k]);
    }
    if (result.min_size_str) |s| {
        result.min_size_str = try allocator.dupe(u8, s);
    }
    if (result.max_size_str) |s| {
        result.max_size_str = try allocator.dupe(u8, s);
    }
    switch (result.output) {
        .save, .compare, .budget => |*path| path.* = try allocator.dupe(u8, path.*),
        else => {},
    }
    if (result.older_str) |s| {
        result.older_str = try allocator.dupe(u8, s);
    }
    return result;
}

/// テスト用: argv スライスを直接渡してパースする（アロケーションなし）。
pub fn parseSlice(argv: []const []const u8) !Args {
    return parseCore(argv);
}

const OutputChoice = struct {
    name: []const u8,
    mode: ?Output,
};

fn resolveOutput(choices: []const OutputChoice, fallback: Output) !Output {
    var selected = fallback;
    var count: usize = 0;
    for (choices) |choice| {
        selected = choice.mode orelse continue;
        count += 1;
    }
    if (count < 2) return selected;

    std.debug.print("error: ", .{});
    for (choices) |choice| {
        if (choice.mode == null) continue;
        count -= 1;
        std.debug.print("{s}", .{choice.name});
        if (count > 0) std.debug.print("{s}", .{if (count == 1) " and " else ", "});
    }
    std.debug.print(" cannot be used together\n", .{});
    return error.InvalidArgument;
}

fn parseSize(raw: ?[]const u8) !?u64 {
    const value = raw orelse return null;
    return size_fmt.parse(value) catch {
        std.debug.print("error: invalid size value '{s}'\n", .{value});
        return error.InvalidArgument;
    };
}

/// `--compare` のファイルを走査前に開く。絶対パスと相対パスの両方を受け付ける。
pub fn ensureCompareFile(path: []const u8) !void {
    const file = if (std.fs.path.isAbsolute(path))
        try std.fs.openFileAbsolute(path, .{})
    else
        try std.fs.cwd().openFile(path, .{});
    file.close();
}

// ─── tests ───────────────────────────────────────────────────────────────────

test "default args" {
    const parsed = try parseSlice(&.{});
    try std.testing.expectEqualStrings(".", parsed.path);
    try std.testing.expectEqual(@as(u32, 3), parsed.depth);
    try std.testing.expectEqual(@as(u32, 10), parsed.top);
    try std.testing.expect(parsed.jobs == null);
    try std.testing.expect(parsed.output == .tree);
    try std.testing.expect(!parsed.follow_links);
    try std.testing.expect(!parsed.cross_mount);
    try std.testing.expect(parsed.min_size_str == null);
    try std.testing.expect(parsed.max_size_str == null);
    try std.testing.expect(parsed.preset == null);
    try std.testing.expect(!parsed.apparent);
    try std.testing.expect(parsed.older_str == null);
    try std.testing.expect(parsed.assert_max == null);
    try std.testing.expect(!parsed.one_level);
    try std.testing.expectEqual(ansi.ColorChoice.auto, parsed.color);
    try std.testing.expectEqual(@as(u8, 0), parsed.exclude_count);
    try std.testing.expectEqual(@as(u8, 0), parsed.only_count);
}

test "parse path" {
    const parsed = try parseSlice(&.{"/tmp"});
    try std.testing.expectEqualStrings("/tmp", parsed.path);
}

test "parse depth long flag" {
    const parsed = try parseSlice(&.{ "/tmp", "--depth", "5" });
    try std.testing.expectEqual(@as(u32, 5), parsed.depth);
}

test "parse top long flag" {
    const parsed = try parseSlice(&.{ "--top", "20" });
    try std.testing.expectEqual(@as(u32, 20), parsed.top);
}

test "parse short flags" {
    const parsed = try parseSlice(&.{ "-d", "2", "-t", "5" });
    try std.testing.expectEqual(@as(u32, 2), parsed.depth);
    try std.testing.expectEqual(@as(u32, 5), parsed.top);
}

test "parse --jobs" {
    const parsed = try parseSlice(&.{ "--jobs", "4" });
    try std.testing.expectEqual(@as(u32, 4), parsed.jobs.?);
}

test "parse -j" {
    const parsed = try parseSlice(&.{ "-j", "1" });
    try std.testing.expectEqual(@as(u32, 1), parsed.jobs.?);
}

test "parse -j 0 clamps to one worker" {
    const parsed = try parseSlice(&.{ "-j", "0" });
    try std.testing.expectEqual(@as(u32, 1), parsed.jobs.?);
}

test "parse -j above the cap is clamped" {
    const parsed = try parseSlice(&.{ "-j", "200000" });
    try std.testing.expectEqual(jobs_limit.clampJobs(200000), parsed.jobs.?);
    try std.testing.expect(parsed.jobs.? < 200000);
    try std.testing.expect(parsed.jobs.? <= jobs_limit.max_jobs);
    const long = try parseSlice(&.{ "--jobs", "200000" });
    try std.testing.expectEqual(parsed.jobs.?, long.jobs.?);
}

test "parse --flat" {
    const parsed = try parseSlice(&.{"--flat"});
    try std.testing.expect(parsed.output == .flat);
}

test "parse --follow-links" {
    const parsed = try parseSlice(&.{"--follow-links"});
    try std.testing.expect(parsed.follow_links);
}

test "parse -L" {
    const parsed = try parseSlice(&.{"-L"});
    try std.testing.expect(parsed.follow_links);
}

test "parse --cross-mount" {
    const parsed = try parseSlice(&.{"--cross-mount"});
    try std.testing.expect(parsed.cross_mount);
}

test "parse -x" {
    const parsed = try parseSlice(&.{"-x"});
    try std.testing.expect(parsed.cross_mount);
}

test "parse --min and --max" {
    const parsed = try parseSlice(&.{ "--min", "100MB", "--max", "1GB" });
    try std.testing.expectEqualStrings("100MB", parsed.min_size_str.?);
    try std.testing.expectEqualStrings("1GB", parsed.max_size_str.?);
}

test "parse --exclude single pattern" {
    const parsed = try parseSlice(&.{ "--exclude", "node_modules" });
    try std.testing.expectEqual(@as(u8, 1), parsed.exclude_count);
    try std.testing.expectEqualStrings("node_modules", parsed.excludePatterns()[0]);
}

test "parse --exclude multiple" {
    const parsed = try parseSlice(&.{ "--exclude", "node_modules", "--exclude", ".git" });
    try std.testing.expectEqual(@as(u8, 2), parsed.exclude_count);
}

test "parse --only with comma-separated patterns" {
    const parsed = try parseSlice(&.{ "--only", "*.jpg,*.png,*.gif" });
    try std.testing.expectEqual(@as(u8, 3), parsed.only_count);
    try std.testing.expectEqualStrings("*.jpg", parsed.onlyPatterns()[0]);
    try std.testing.expectEqualStrings("*.png", parsed.onlyPatterns()[1]);
    try std.testing.expectEqualStrings("*.gif", parsed.onlyPatterns()[2]);
}

test "parse --preset dev" {
    const parsed = try parseSlice(&.{ "--preset", "dev" });
    try std.testing.expectEqual(Preset.dev, parsed.preset.?);
}

test "parse --preset media" {
    const parsed = try parseSlice(&.{ "--preset", "media" });
    try std.testing.expectEqual(Preset.media, parsed.preset.?);
}

test "parse --preset logs" {
    const parsed = try parseSlice(&.{ "--preset", "logs" });
    try std.testing.expectEqual(Preset.logs, parsed.preset.?);
}

test "parse --preset unknown returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--preset", "unknown" }));
}

test "unknown option returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--unknown"}));
}

test "missing depth value returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--depth"}));
}

test "non-numeric depth returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--depth", "abc" }));
}

test "missing top value returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--top"}));
}

test "non-numeric top returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--top", "xyz" }));
}

test "multiple paths with options and report conflicts" {
    const paths = try parseSlice(&.{ "/tmp", "--apparent", "/var" });
    try std.testing.expectEqualStrings("/var", paths.paths.items[1]);
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--json", "/tmp", "/var" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--files", "--group-by=cache" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--group-by=other"}));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--assert-growth=1MB"}));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--compare=x", "--assert-growth=no" }));
    const many = [_][]const u8{"."} ** 65;
    try std.testing.expectError(error.InvalidArgument, parseSlice(&many));
}

test "parse --help sets help flag" {
    const parsed = try parseSlice(&.{"--help"});
    try std.testing.expect(parsed.help);
}

test "parse -h sets help flag" {
    const parsed = try parseSlice(&.{"-h"});
    try std.testing.expect(parsed.help);
}

test "parse --version sets version flag" {
    const parsed = try parseSlice(&.{"--version"});
    try std.testing.expect(parsed.version);
}

test "parse -V sets version flag" {
    const parsed = try parseSlice(&.{"-V"});
    try std.testing.expect(parsed.version);
}

test "default args: help and version are false" {
    const parsed = try parseSlice(&.{});
    try std.testing.expect(!parsed.help);
    try std.testing.expect(!parsed.version);
}

test "parse --json sets json flag" {
    const parsed = try parseSlice(&.{"--json"});
    try std.testing.expect(parsed.output == .json);
}

test "parse --csv sets csv flag" {
    const parsed = try parseSlice(&.{"--csv"});
    try std.testing.expect(parsed.output == .csv);
}

test "parse --save sets save_path" {
    const parsed = try parseSlice(&.{ "--save", "snapshot.json" });
    try std.testing.expectEqualStrings("snapshot.json", parsed.output.save);
}

test "parse --save missing path returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--save"}));
}

test "parse --apparent sets apparent flag" {
    const parsed = try parseSlice(&.{"--apparent"});
    try std.testing.expect(parsed.apparent);
}

test "parse --older sets older_str" {
    const parsed = try parseSlice(&.{ "--older", "30d" });
    try std.testing.expectEqualStrings("30d", parsed.older_str.?);
}

test "parse --older missing value returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--older"}));
}

test "parse --assert-max sets assert_max" {
    const parsed = try parseSlice(&.{ "--assert-max", "500MB" });
    try std.testing.expectEqual(@as(?u64, 500 << 20), parsed.assert_max);
}

test "parse --assert-max missing value returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--assert-max"}));
}

test "parse --compare sets compare_path" {
    const parsed = try parseSlice(&.{ "--compare", "snap.json" });
    try std.testing.expectEqualStrings("snap.json", parsed.output.compare);
}

test "parse --compare missing path returns error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--compare"}));
}

test "parse -1 sets one_level flag" {
    const parsed = try parseSlice(&.{"-1"});
    try std.testing.expect(parsed.one_level);
}

test "parse --one-level sets one_level flag" {
    const parsed = try parseSlice(&.{"--one-level"});
    try std.testing.expect(parsed.one_level);
}

test "parse -i sets interactive flag" {
    const parsed = try parseSlice(&.{"-i"});
    try std.testing.expect(parsed.output == .interactive);
}

test "parse --interactive sets interactive flag" {
    const parsed = try parseSlice(&.{"--interactive"});
    try std.testing.expect(parsed.output == .interactive);
}

fn expectOutputConflict(argv: []const []const u8) !void {
    try std.testing.expectError(error.InvalidArgument, parseSlice(argv));
}

// Issue #100: 同時に使えない出力は、後から書いた方を黙って捨てずに拒否する。
test "exclusive output options are rejected" {
    try expectOutputConflict(&.{ "--json", "--csv" });
    try expectOutputConflict(&.{ "--csv", "--json" });
    try expectOutputConflict(&.{ "--json", "--flat" });
    try expectOutputConflict(&.{ "--csv", "--flat" });
    try expectOutputConflict(&.{ "--json", "-i" });
    try expectOutputConflict(&.{ "--csv", "--interactive" });
    try expectOutputConflict(&.{ "--flat", "-i" });
    try expectOutputConflict(&.{ "--flat", "--interactive" });
    try expectOutputConflict(&.{ "--save", "a.json", "--json" });
    try expectOutputConflict(&.{ "--save", "a.json", "--csv" });
    try expectOutputConflict(&.{ "--save", "a.json", "--compare", "b.json" });
    try expectOutputConflict(&.{ "--save", "a.json", "--flat" });
    try expectOutputConflict(&.{ "--save", "a.json", "-i" });
    try expectOutputConflict(&.{ "--compare", "a.json", "--json" });
    try expectOutputConflict(&.{ "--compare", "a.json", "--csv" });
    try expectOutputConflict(&.{ "--compare", "a.json", "--flat" });
    try expectOutputConflict(&.{ "--compare", "a.json", "--interactive" });
    try expectOutputConflict(&.{ "--json", "--csv", "--flat" });
}

// Issue #100: --assert-max は出力オプションと併用できる。
test "assert-max combines with one output option" {
    const json = try parseSlice(&.{ "--assert-max", "1TB", "--json" });
    try std.testing.expectEqual(@as(?u64, 1 << 40), json.assert_max);
    try std.testing.expect(json.output == .json);

    const flat = try parseSlice(&.{ "--assert-max", "500MB", "--flat" });
    try std.testing.expect(flat.output == .flat);
    try std.testing.expectEqual(@as(?u64, 500 << 20), flat.assert_max);

    const compared = try parseSlice(&.{ "--assert-max", "1KB", "--compare", "snap.json" });
    try std.testing.expectEqualStrings("snap.json", compared.output.compare);
    try std.testing.expectEqual(@as(?u64, 1 << 10), compared.assert_max);

    const saved = try parseSlice(&.{ "--save", "out.json", "--assert-max", "2KB" });
    try std.testing.expectEqualStrings("out.json", saved.output.save);

    const interactive = try parseSlice(&.{ "--assert-max", "1KB", "-i" });
    try std.testing.expect(interactive.output == .interactive);
    try std.testing.expect(interactive.assert_max != null);
}

// Issue #100: サイズ文字列はスキャン前、つまり解析の時点で不正なら拒否する。
test "invalid size options are rejected while parsing" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--assert-max", "foo", "." }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--min", "foo" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--max", "nope" }));
}

test "help and version do not reject other options" {
    const help = try parseSlice(&.{ "--help", "--json", "--csv", "--assert-max", "foo" });
    try std.testing.expect(help.help);
    const version = try parseSlice(&.{ "-V", "--flat", "-i" });
    try std.testing.expect(version.version);
}

test "compare file is opened before the scan" {
    var missing_buf: [std.fs.max_path_bytes]u8 = undefined;
    const missing = blk: {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        break :blk try tmp.dir.realpath(".", &missing_buf);
    };
    try std.testing.expectError(error.FileNotFound, ensureCompareFile(missing));

    var live = std.testing.tmpDir(.{});
    defer live.cleanup();
    try live.dir.writeFile(.{ .sub_path = "snap.json", .data = "{}" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try live.dir.realpath("snap.json", &buf);
    try ensureCompareFile(path);

    const relative_name = "sz-issue-100-compare.json";
    const created = try std.fs.cwd().createFile(relative_name, .{ .truncate = true });
    created.close();
    defer std.fs.cwd().deleteFile(relative_name) catch {};
    try ensureCompareFile(relative_name);
}

fn commaPatterns(buf: []u8, count: usize) []const u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (n < count) : (n += 1) {
        if (n != 0) {
            buf[i] = ',';
            i += 1;
        }
        buf[i] = 'a';
        i += 1;
    }
    return buf[0..i];
}

// Issue #101: `--opt=value`、短縮オプションの結合、`--` を解釈する。
test "common argument notation" {
    const parsed = try parseSlice(&.{ "--depth=2", "-Lx", "--", "-dir" });
    try std.testing.expectEqual(@as(u32, 2), parsed.depth);
    try std.testing.expect(parsed.follow_links);
    try std.testing.expect(parsed.cross_mount);
    try std.testing.expectEqualStrings("-dir", parsed.path);
}

test "attached short values" {
    const parsed = try parseSlice(&.{ "-d3", "-t4", "-j2", "-m1KB", "-M2KB" });
    try std.testing.expectEqual(@as(u32, 3), parsed.depth);
    try std.testing.expectEqual(@as(u32, 4), parsed.top);
    try std.testing.expectEqual(@as(u32, 2), parsed.jobs.?);
    try std.testing.expectEqualStrings("1KB", parsed.min_size_str.?);
    try std.testing.expectEqualStrings("2KB", parsed.max_size_str.?);
}

test "combined flags with a trailing attached value" {
    const parsed = try parseSlice(&.{"-xLd1"});
    try std.testing.expect(parsed.cross_mount);
    try std.testing.expect(parsed.follow_links);
    try std.testing.expectEqual(@as(u32, 1), parsed.depth);
}

test "tokens after -- are paths" {
    const parsed = try parseSlice(&.{ "--", "--depth=2" });
    try std.testing.expectEqualStrings("--depth=2", parsed.path);
    try std.testing.expectEqual(@as(u32, default_depth), parsed.depth);

    const dash = try parseSlice(&.{ "--", "-" });
    try std.testing.expectEqualStrings("-", dash.path);
    try std.testing.expectEqualStrings("extra", (try parseSlice(&.{ "--", "-dir", "extra" })).paths.items[1]);
}

test "a lone dash is an unknown option" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"-"}));
}

test "unknown short option in a cluster" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"-Lz"}));
}

test "flags reject an equals value" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--flat=yes"}));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--json=true"}));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--follow-links=1"}));
}

test "empty equals value is rejected" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--depth="}));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--jobs="}));
}

test "equals form for strings, presets, and clamped jobs" {
    const parsed = try parseSlice(&.{ "--exclude=node_modules,.git", "--only=*.jpg,*.png", "--preset=media", "--older=30d", "--assert-max=1KB", "--save=out.json" });
    try std.testing.expectEqual(@as(u8, 2), parsed.exclude_count);
    try std.testing.expectEqualStrings("node_modules", parsed.excludePatterns()[0]);
    try std.testing.expectEqualStrings(".git", parsed.excludePatterns()[1]);
    try std.testing.expectEqual(@as(u8, 2), parsed.only_count);
    try std.testing.expectEqualStrings("*.jpg", parsed.onlyPatterns()[0]);
    try std.testing.expectEqualStrings("*.png", parsed.onlyPatterns()[1]);
    try std.testing.expectEqual(Preset.media, parsed.preset.?);
    try std.testing.expectEqualStrings("30d", parsed.older_str.?);
    try std.testing.expectEqual(@as(?u64, 1 << 10), parsed.assert_max);
    try std.testing.expectEqualStrings("out.json", parsed.output.save);

    const jobs = try parseSlice(&.{"--jobs=200000"});
    try std.testing.expectEqual(jobs_limit.clampJobs(200000), jobs.jobs.?);
}

test "equals form still rejects conflicting outputs" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--save=a.json", "--json" }));
}

test "parse --color auto always and never" {
    const auto_eq = try parseSlice(&.{"--color=auto"});
    try std.testing.expectEqual(ansi.ColorChoice.auto, auto_eq.color);
    const always = try parseSlice(&.{ "--color", "always" });
    try std.testing.expectEqual(ansi.ColorChoice.always, always.color);
    const never = try parseSlice(&.{"--color=never"});
    try std.testing.expectEqual(ansi.ColorChoice.never, never.color);
}

test "invalid --color is rejected" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--color"}));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--color="}));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{"--color=rainbow"}));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--color", "always", "--color=never" }));
}

test "repeating a value option is an error" {
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--depth", "1", "--depth=2" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "-t", "1", "--top", "2" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--jobs=1", "-j", "2" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--min=1KB", "-m", "2KB" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--preset", "dev", "--preset=logs" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--save", "a.json", "--save=b.json" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--compare=a.json", "--compare", "b.json" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--older=1d", "--older", "2d" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--assert-max=1KB", "--assert-max", "2KB" }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--max=1KB", "-M", "2KB" }));
}

test "pattern count at the limit is accepted" {
    var buf: [80]u8 = undefined;
    const exact = commaPatterns(&buf, MAX_PATTERNS);
    const excluded = try parseSlice(&.{ "--exclude", exact });
    try std.testing.expectEqual(@as(u8, @intCast(MAX_PATTERNS)), excluded.exclude_count);

    var argv: [MAX_PATTERNS * 2][]const u8 = undefined;
    for (0..MAX_PATTERNS) |n| {
        argv[n * 2] = "--only";
        argv[n * 2 + 1] = "x";
    }
    const only = try parseSlice(&argv);
    try std.testing.expectEqual(@as(u8, @intCast(MAX_PATTERNS)), only.only_count);
}

test "pattern count above the limit is an error" {
    var buf: [80]u8 = undefined;
    const too_many = commaPatterns(&buf, MAX_PATTERNS + 1);
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--exclude", too_many }));
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{ "--only", too_many }));

    var eq_buf: [96]u8 = undefined;
    const prefix = "--exclude=";
    @memcpy(eq_buf[0..prefix.len], prefix);
    const body = commaPatterns(eq_buf[prefix.len..], MAX_PATTERNS + 1);
    try std.testing.expectError(error.InvalidArgument, parseSlice(&.{eq_buf[0 .. prefix.len + body.len]}));

    var argv: [MAX_PATTERNS * 2 + 2][]const u8 = undefined;
    for (0..MAX_PATTERNS + 1) |n| {
        argv[n * 2] = "--exclude";
        argv[n * 2 + 1] = "x";
    }
    try std.testing.expectError(error.InvalidArgument, parseSlice(&argv));
}

test "parse resolves quiet mode and preserves snapshot size labels" {
    const parsed = try parseSlice(&.{ "--min=1kb", "--max=2MB", "--assert-max=4MB" });
    try std.testing.expect(parsed.output == .quiet);
    try std.testing.expectEqual(@as(?u64, 1024), parsed.min_size);
    try std.testing.expectEqual(@as(?u64, 2097152), parsed.max_size);
    try std.testing.expectEqualStrings("1kb", parsed.min_size_str.?);
    try std.testing.expectEqualStrings("2MB", parsed.max_size_str.?);
}
