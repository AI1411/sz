const std = @import("std");
const types = @import("types");
const size_fmt = @import("size_fmt");
const posix = std.posix;
const term_safe = @import("term_safe");

// ─── ターミナル制御 ────────────────────────────────────────────────────────────

/// 保存しておいたオリジナルの termios 設定
var original_termios: posix.termios = undefined;

/// stdin のファイルディスクリプタ
const STDIN_FD: posix.fd_t = 0;
/// stdout のファイルディスクリプタ
const STDOUT_FD: posix.fd_t = 1;

/// original_termios を保存済みか。シグナルハンドラと panic からも読む。
var termios_saved = std.atomic.Value(bool).init(false);
/// raw モードへ入ったあとか。復元は一度だけ行う。
var terminal_active = std.atomic.Value(bool).init(false);

/// 端末が無い `-i` を走査前に断るときのメッセージ。
pub const interactive_requires_terminal_message = "sz: --interactive requires a terminal\n";

/// stdin と stdout が両方端末のときだけ TUI を起動できる。
/// どちらかがパイプやファイルだと tcgetattr は失敗する。
pub fn terminalAvailable() bool {
    return interactiveTerminalReady(posix.isatty(STDIN_FD), posix.isatty(STDOUT_FD));
}

fn interactiveTerminalReady(stdin_is_tty: bool, stdout_is_tty: bool) bool {
    return stdin_is_tty and stdout_is_tty;
}

test "interactive mode requires a terminal on both stdin and stdout" {
    try std.testing.expect(interactiveTerminalReady(true, true));
    try std.testing.expect(!interactiveTerminalReady(false, true));
    try std.testing.expect(!interactiveTerminalReady(true, false));
    try std.testing.expect(!interactiveTerminalReady(false, false));
}

/// ターミナルを raw モードに切り替える。
/// ISIG は無効のままにする。Ctrl-C はシグナルにならず 0x03 として届き、通常の終了経路で抜ける。
fn enterRawMode() !void {
    if (!terminalAvailable()) return error.NotATerminal;
    original_termios = try posix.tcgetattr(STDIN_FD);
    termios_saved.store(true, .release);
    // 端末を変える前に終了シグナルを捕まえる。ここから先に殺されても復元できる。
    setupShutdownHandlers();

    var raw = original_termios;

    // 入力フラグ: Ctrl-S/Q フロー制御・改行変換・パリティ・BREAK を無効化
    raw.iflag.BRKINT = false;
    raw.iflag.ICRNL = false;
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.IXON = false;
    // 出力フラグ: 後処理を無効化
    raw.oflag.OPOST = false;
    // 文字サイズを 8bit に設定
    raw.cflag.CSIZE = .CS8;
    // ローカルフラグ: エコー・カノニカル・シグナル・拡張を無効化
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.IEXTEN = false;
    raw.lflag.ISIG = false;
    // 読み取り: 最低1文字・タイムアウトなし
    raw.cc[@intFromEnum(posix.V.MIN)] = 1;
    raw.cc[@intFromEnum(posix.V.TIME)] = 0;

    try posix.tcsetattr(STDIN_FD, .FLUSH, raw);
    terminal_active.store(true, .release);
}

fn writeAllRaw(fd: posix.fd_t, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = posix.write(fd, bytes[off..]) catch return;
        if (n == 0) return;
        off += n;
    }
}

/// termios、カーソル表示、代替スクリーンを起動前へ戻す。
/// 正常終了の defer、SIGTERM / SIGHUP / SIGINT、panic のどれから呼ばれても一度だけ行う。
pub fn restoreTerminal() void {
    if (!terminal_active.swap(false, .acq_rel)) return;
    writeAllRaw(STDOUT_FD, esc.leave_screen);
    if (termios_saved.load(.acquire)) {
        posix.tcsetattr(STDIN_FD, .FLUSH, original_termios) catch {};
    }
}

/// ANSI エスケープシーケンスをまとめた定数
const esc = struct {
    const clear_screen = "\x1b[2J";
    const cursor_home = "\x1b[H";
    const cursor_hide = "\x1b[?25l";
    const cursor_show = "\x1b[?25h";
    const alt_on = "\x1b[?1049h";
    const alt_off = "\x1b[?1049l";
    /// 代替スクリーンへ入り、カーソルを隠す。
    const enter_screen = alt_on ++ cursor_hide;
    /// カーソルを戻し、代替スクリーンを抜けて起動前の画面を復元する。画面は消さない。
    const leave_screen = cursor_show ++ alt_off;
    const reset = "\x1b[0m";
    const bold = "\x1b[1m";
    const dim = "\x1b[2m";
    const fg_cyan = "\x1b[36m";
    const fg_red = "\x1b[31m";
    const bg_blue = "\x1b[44m";
    const fg_white = "\x1b[37m";
};

// ─── SIGWINCH: ターミナルリサイズシグナル ────────────────────────────────────

/// SIGWINCH を受信したかどうかのフラグ (シグナルハンドラから書き込む)
var sigwinch_received = std.atomic.Value(bool).init(false);

/// SIGWINCH シグナルハンドラ
fn handleSigWinch(_: i32) callconv(.c) void {
    sigwinch_received.store(true, .monotonic);
}

/// SIGWINCH ハンドラを登録する
fn setupSigWinch() void {
    const act = posix.Sigaction{
        .handler = .{ .handler = handleSigWinch },
        .mask = posix.sigemptyset(),
        .flags = 0, // SA_RESTART を付けないことで read() が EINTR で中断される
    };
    posix.sigaction(posix.SIG.WINCH, &act, null);
}

/// SIGTERM / SIGHUP / SIGINT。端末を戻してからデフォルト動作で終了する。
/// defer は走らないため、ここで復元しないと raw モードのまま残る。
fn handleShutdown(sig: i32) callconv(.c) void {
    restoreTerminal();
    const reset = posix.Sigaction{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    const signo = std.math.cast(u6, sig) orelse posix.exit(1);
    posix.sigaction(signo, &reset, null);
    if (posix.raise(signo)) |_| {} else |_| {}
    posix.exit(1);
}

fn setupShutdownHandlers() void {
    const act = posix.Sigaction{
        .handler = .{ .handler = handleShutdown },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.TERM, &act, null);
    posix.sigaction(posix.SIG.HUP, &act, null);
    posix.sigaction(posix.SIG.INT, &act, null);
}

// ─── ソートモード ─────────────────────────────────────────────────────────────

/// ソート順の種類
const SortMode = enum {
    size,
    name,
    file_count,
    growth,

    /// 次のソートモードにサイクルする
    fn next(self: SortMode) SortMode {
        return switch (self) {
            .size => .name,
            .name => .file_count,
            .file_count => .growth,
            .growth => .size,
        };
    }

    /// 表示ラベルを返す
    fn label(self: SortMode) []const u8 {
        return switch (self) {
            .size => "size",
            .name => "name",
            .file_count => "files",
            .growth => "growth",
        };
    }
};

// ─── キー入力 ─────────────────────────────────────────────────────────────────

const Key = enum {
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    enter,
    rescan,
    sort, // s: ソート切替
    delete, // d: 削除操作
    confirm_yes, // y: 削除確認ダイアログで「はい」
    confirm_no, // n: 削除確認ダイアログで「いいえ」
    escape, // ESC: キャンセル
    quit,
    ctrl_c, // 0x03: ISIG 無効時の Ctrl-C
    unknown,
};

/// 1 回の read に複数キーが載ることと、ESC シーケンスが分割して届くことに備えた入力バッファ。
const KeyParser = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,

    fn push(self: *KeyParser, bytes: []const u8) void {
        const n = @min(bytes.len, self.buf.len - self.len);
        if (n == 0) return;
        @memcpy(self.buf[self.len..][0..n], bytes[0..n]);
        self.len += n;
    }

    /// 先頭が完成したキーならそれを返す。途中の ESC シーケンスなら null。
    fn take(self: *KeyParser) ?Key {
        const parsed = classifyKey(self.buf[0..self.len]) orelse return null;
        self.consume(parsed.consumed);
        return parsed.key;
    }

    /// 続きが来ないと分かったときに呼ぶ。単独 ESC はキャンセル、途中のシーケンスは捨てる。
    fn flushIncomplete(self: *KeyParser) Key {
        if (self.len == 1 and self.buf[0] == 0x1b) {
            self.consume(1);
            return .escape;
        }
        self.len = 0;
        return .unknown;
    }

    fn consume(self: *KeyParser, n: usize) void {
        const rest = self.len - n;
        std.mem.copyForwards(u8, self.buf[0..rest], self.buf[n..][0..rest]);
        self.len = rest;
    }
};

const ClassifiedKey = struct {
    key: Key,
    consumed: usize,
};

/// CSI / SS3 の終端。パラメータと中間バイトの次に来る 1 バイト。
fn isEscFinal(b: u8) bool {
    return b >= 0x40 and b <= 0x7E;
}

fn classifyKey(buf: []const u8) ?ClassifiedKey {
    if (buf.len == 0) return null;
    if (buf[0] != 0x1b) return .{ .key = keyFromByte(buf[0]), .consumed = 1 };
    if (buf.len == 1) return null;
    if (buf[1] == '[') return classifyCsi(buf);
    if (buf[1] == 'O') {
        if (buf.len < 3) return null;
        return .{ .key = keyFromSs3(buf[2]), .consumed = 3 };
    }
    // ESC の次がシーケンスでなければ、ESC 自体が 1 キー。残りは次のキー。
    return .{ .key = .escape, .consumed = 1 };
}

fn classifyCsi(buf: []const u8) ?ClassifiedKey {
    if (buf.len < 3) return null;
    var i: usize = 2;
    while (i < buf.len) : (i += 1) {
        const b = buf[i];
        if (isEscFinal(b)) {
            return .{ .key = keyFromCsi(buf[2 .. i + 1]), .consumed = i + 1 };
        }
        // パラメータ 0x30-0x3F、中間バイト 0x20-0x2F 以外はシーケンスではない。
        if (b < 0x20 or b > 0x3F or i - 2 >= 32) {
            return .{ .key = .escape, .consumed = 1 };
        }
    }
    return null;
}

fn keyFromByte(b: u8) Key {
    return switch (b) {
        0x03 => .ctrl_c,
        'q', 'Q' => .quit,
        '\r', '\n' => .enter,
        'r', 'R' => .rescan,
        's', 'S' => .sort,
        'd', 'D' => .delete,
        'y', 'Y' => .confirm_yes,
        'n', 'N' => .confirm_no,
        'k', 'K' => .up,
        'j', 'J' => .down,
        else => .unknown,
    };
}

fn keyFromSs3(b: u8) Key {
    return switch (b) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        else => .unknown,
    };
}

fn keyFromCsi(body: []const u8) Key {
    if (body.len == 0) return .unknown;
    const final = body[body.len - 1];
    if (final == '~') {
        const code = csiCode(body[0 .. body.len - 1]);
        return switch (code) {
            1, 7 => .home,
            4, 8 => .end,
            5 => .page_up,
            6 => .page_down,
            else => .unknown,
        };
    }
    return switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        else => .unknown,
    };
}

/// `~` の前の番号。修飾キー `5;3` は `;` の前だけを見る。
fn csiCode(body: []const u8) u16 {
    var n: u16 = 0;
    var any = false;
    for (body) |b| {
        if (b == ';') break;
        if (b < '0' or b > '9') return 0;
        any = true;
        n = n *| 10 +| (b - '0');
    }
    return if (any) n else 0;
}

/// 読み取ったバイト列の先頭キー。テストと、1 チャンクが 1 キーのとき用。
fn decodeKey(buf: []const u8) Key {
    var parser = KeyParser{};
    parser.push(buf);
    if (parser.take()) |key| return key;
    return parser.flushIncomplete();
}

/// Ctrl-C は削除確認中でも TUI を終了する。q は確認中ならキャンセルのまま。
fn shouldLeaveTui(key: Key, confirm_delete: bool) bool {
    if (key == .ctrl_c) return true;
    return key == .quit and !confirm_delete;
}

/// 矢印・j/k・Home/End・PageUp/PageDown の移動先。page_rows が 0 のときは 1 行ずつ。
fn cursorAfter(cursor: usize, len: usize, key: Key, page_rows: usize) usize {
    if (len == 0) return 0;
    const last = len - 1;
    const page = if (page_rows == 0) 1 else page_rows;
    return switch (key) {
        .up => if (cursor == 0) 0 else cursor - 1,
        .down => if (cursor >= last) last else cursor + 1,
        .home => 0,
        .end => last,
        .page_up => if (cursor > page) cursor - page else 0,
        .page_down => blk: {
            const next = cursor +| page;
            break :blk if (next > last) last else next;
        },
        else => if (cursor > last) last else cursor,
    };
}

/// 分割された ESC シーケンスの続きを待つ。端末はシーケンスを続けて送るが、SSH では read が分かれる。
const esc_seq_wait_ms: i32 = 200;

const InputWait = enum { ready, timeout };

fn waitForInput(timeout_ms: i32) !InputWait {
    var fds = [_]posix.pollfd{.{
        .fd = STDIN_FD,
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    // EINTR は poll 側でやり直す。ここは「続報が来たか」だけを見る。
    const n = try posix.poll(&fds, timeout_ms);
    if (n == 0) return .timeout;
    return .ready;
}

/// read の余りと、まだ終端が来ていない ESC シーケンスを次の呼び出しまで保持する。
var input_parser = KeyParser{};

/// stdin を差し替えるテストが並列でもバッファと fd を壊さないようにする。
var stdin_test_lock: std.Thread.Mutex = .{};

fn beginStdinTest() void {
    stdin_test_lock.lock();
    input_parser = .{};
}

fn endStdinTest() void {
    input_parser = .{};
    stdin_test_lock.unlock();
}

/// stdin から 1 キーを読む。同じ read に載った後続キーはバッファに残し、次の呼び出しで返す。
fn readKey() !Key {
    while (true) {
        if (input_parser.take()) |key| return key;

        if (input_parser.len > 0) {
            switch (try waitForInput(esc_seq_wait_ms)) {
                .timeout => return input_parser.flushIncomplete(),
                .ready => {},
            }
        }

        const n = posix.read(STDIN_FD, input_parser.buf[input_parser.len..]) catch |err| {
            // SIGWINCH 等によるシステムコール割り込みは無視して再描画させる
            if (err == error.Interrupted) return .unknown;
            return err;
        };
        // 0 バイトは EOF。unknown のままだと切断後も read がすぐ返り、再描画が止まらない。
        if (n == 0) {
            if (input_parser.len > 0) return input_parser.flushIncomplete();
            return .quit;
        }
        input_parser.len += n;
    }
}

// ─── 表示アイテムリスト ────────────────────────────────────────────────────────

/// 画面上の1行に対応するアイテム
const Item = struct {
    entry: *const types.DirEntry,
    depth: u32,
    is_last: bool,
    /// 展開済みかどうか
    expanded: bool,
    /// フラットリスト上の親。現在表示中ルートの直下は null。
    parent_index: ?usize,
};

/// children をソートモードに従ってインデックスのスライスとして返す。
/// 呼び出し元が allocator.free する責任を持つ。
fn sortedChildIndices(
    allocator: std.mem.Allocator,
    children: []const types.DirEntry,
    sort_mode: SortMode,
) ![]usize {
    return sortedWithBaseline(allocator, children, sort_mode, null);
}

const Baseline = std.AutoHashMapUnmanaged(*const types.DirEntry, u64);

fn growth(entry: *const types.DirEntry, baseline: ?*const Baseline) i128 {
    const before = if (baseline) |sizes| sizes.get(entry) orelse 0 else 0;
    return @as(i128, entry.total_size) - before;
}

fn sortedWithBaseline(
    allocator: std.mem.Allocator,
    children: []const types.DirEntry,
    sort_mode: SortMode,
    baseline: ?*const Baseline,
) ![]usize {
    const indices = try allocator.alloc(usize, children.len);
    for (indices, 0..) |*idx, i| idx.* = i;

    const SortCtx = struct {
        children: []const types.DirEntry,
        mode: SortMode,
        baseline: ?*const Baseline,

        fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const ca = ctx.children[a];
            const cb = ctx.children[b];
            return switch (ctx.mode) {
                .growth => growth(&ctx.children[a], ctx.baseline) > growth(&ctx.children[b], ctx.baseline),
                .size => ca.total_size > cb.total_size,
                .name => std.mem.lessThan(u8, ca.nameSlice(), cb.nameSlice()),
                .file_count => ca.file_count > cb.file_count,
            };
        }
    };

    std.sort.block(usize, indices, SortCtx{ .children = children, .mode = sort_mode, .baseline = baseline }, SortCtx.lessThan);
    return indices;
}

/// DirEntry ツリーを深さ優先でフラットなリストに展開する。
/// expanded_set に含まれるエントリの子も再帰的に追加する。
/// deleted_set に含まれるエントリはスキップする。
fn buildItemList(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Item),
    entry: *const types.DirEntry,
    depth: u32,
    is_last: bool,
    expanded_set: *const std.AutoHashMap(usize, void),
    deleted_set: *const std.AutoHashMap(usize, void),
    sort_mode: SortMode,
    parent_index: ?usize,
    sort_cache: ?*SortCache,
) !void {
    const my_index = list.items.len;
    const ptr_key = @intFromPtr(entry);
    const expanded = expanded_set.contains(ptr_key);
    try list.append(allocator, .{
        .entry = entry,
        .depth = depth,
        .is_last = is_last,
        .expanded = expanded,
        .parent_index = parent_index,
    });
    if (expanded and entry.children.len > 0) {
        var owned_indices: ?[]usize = null;
        defer if (owned_indices) |owned| allocator.free(owned);
        const indices: []const usize = if (sort_cache) |cache|
            try cache.order(allocator, entry, sort_mode)
        else blk: {
            const owned = try sortedChildIndices(allocator, entry.children, sort_mode);
            owned_indices = owned;
            break :blk owned;
        };

        // 削除済みを除いた表示件数を先にカウント
        var visible: usize = 0;
        for (indices) |idx| {
            if (!deleted_set.contains(@intFromPtr(&entry.children[idx]))) visible += 1;
        }

        var vi: usize = 0;
        for (indices) |idx| {
            const child = &entry.children[idx];
            if (deleted_set.contains(@intFromPtr(child))) continue;
            vi += 1;
            try buildItemList(allocator, list, child, depth + 1, vi == visible, expanded_set, deleted_set, sort_mode, my_index, sort_cache);
        }
    }
}

/// スキャン基準パス、ドリルダウンした祖先、展開リスト上の対象から削除パスを作る。
/// リストの parent_index が展開した祖先。ドリルダウン分はリストに含まれない。
fn deleteTargetPath(
    scan_base_path: []const u8,
    drilled: []const *const types.DirEntry,
    list: []const Item,
    index: usize,
    buf: *[std.fs.max_path_bytes]u8,
) ![]const u8 {
    var fbs = std.io.fixedBufferStream(buf);
    const w = fbs.writer();
    try w.writeAll(scan_base_path);
    for (drilled) |entry| {
        try w.writeByte('/');
        try w.writeAll(entry.nameSlice());
    }
    try writeExpandedPath(list, index, w);
    return fbs.getWritten();
}

/// 展開ツリー上の祖先から順に `/name` を書き出す。
fn writeExpandedPath(list: []const Item, index: usize, w: anytype) !void {
    if (list[index].parent_index) |parent| {
        try writeExpandedPath(list, parent, w);
    }
    try w.writeByte('/');
    try w.writeAll(list[index].entry.nameSlice());
}

// ─── 状態 ─────────────────────────────────────────────────────────────────────

/// ディレクトリごとのソート済み子インデックス。ソートモードが変わるまで残す。
const SortCache = struct {
    baseline: Baseline = .{},
    mode: SortMode = .size,
    entries: std.AutoHashMap(usize, []usize),

    fn deinit(self: *SortCache, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.entries.deinit();
        self.baseline.deinit(allocator);
    }

    fn clear(self: *SortCache, allocator: std.mem.Allocator) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| allocator.free(entry.value_ptr.*);
        self.entries.clearRetainingCapacity();
    }

    fn order(
        self: *SortCache,
        allocator: std.mem.Allocator,
        entry: *const types.DirEntry,
        mode: SortMode,
    ) ![]const usize {
        if (self.mode != mode) {
            self.clear(allocator);
            self.mode = mode;
        }
        const key = @intFromPtr(entry);
        if (self.entries.get(key)) |cached| return cached;
        const indices = try sortedWithBaseline(allocator, entry.children, mode, &self.baseline);
        errdefer allocator.free(indices);
        try self.entries.put(key, indices);
        return indices;
    }
};

const State = struct {
    allocator: std.mem.Allocator,
    /// ルートスタック (ドリルダウン用)。最初の要素が元ルート。
    root_stack: std.ArrayList(*const types.DirEntry),
    /// 展開済みエントリの集合 (ポインタ整数値をキーとする)
    expanded: std.AutoHashMap(usize, void),
    /// 削除済みエントリの集合 (ポインタ整数値をキーとする)
    deleted: std.AutoHashMap(usize, void),
    /// カーソル位置 (現在表示中のフラットリストのインデックス)
    cursor: usize,
    /// 現在のソートモード
    sort_mode: SortMode,
    /// 削除確認ダイアログ表示中かどうか
    confirm_delete: bool,
    /// スキャンのベースパス (絶対パス)
    scan_base_path: []const u8,
    /// 直近の削除失敗メッセージ。status_len == 0 なら未設定。
    status_buf: [384]u8 = undefined,
    status_len: usize = 0,
    before_deletion: Baseline = .{},
    /// 展開中ディレクトリのソート結果。ソートモードか削除で捨てる。
    sort_cache: SortCache,
    /// 画面用のフラットリスト。展開・ドリル・ソート・削除のときだけ作り直す。
    items: std.ArrayList(Item) = .{},
    items_valid: bool = false,

    fn init(allocator: std.mem.Allocator, root: *const types.DirEntry, scan_base_path: []const u8) !State {
        var stack: std.ArrayList(*const types.DirEntry) = .{};
        try stack.append(allocator, root);
        return State{
            .allocator = allocator,
            .root_stack = stack,
            .expanded = std.AutoHashMap(usize, void).init(allocator),
            .deleted = std.AutoHashMap(usize, void).init(allocator),
            .cursor = 0,
            .sort_mode = .size,
            .confirm_delete = false,
            .scan_base_path = scan_base_path,
            .sort_cache = .{ .entries = std.AutoHashMap(usize, []usize).init(allocator) },
        };
    }

    // Match siblings by name. Preserve navigation without retaining pointers
    // into the previous scan arena.
    fn restoreTree(self: *State, old: *const State, previous: *const types.DirEntry, current: *const types.DirEntry, selected: ?*const types.DirEntry, restored: *?*const types.DirEntry) !void {
        try self.sort_cache.baseline.put(self.allocator, current, old.before_deletion.get(previous) orelse previous.total_size);
        if (previous == selected) restored.* = current;
        if (old.expanded.contains(@intFromPtr(previous))) try self.expanded.put(@intFromPtr(current), {});
        const depth = self.root_stack.items.len;
        if (depth < old.root_stack.items.len and previous == old.root_stack.items[depth])
            try self.root_stack.append(self.allocator, current);

        if (current.children.len == 0 or previous.children.len == 0) return;
        var siblings = std.StringHashMap(*const types.DirEntry).init(self.allocator);
        defer siblings.deinit();
        for (previous.children) |*child| {
            if (!old.deleted.contains(@intFromPtr(child))) try siblings.put(child.nameSlice(), child);
        }
        for (current.children) |*child| {
            const before = siblings.get(child.nameSlice()) orelse continue;
            try self.restoreTree(old, before, child, selected, restored);
        }
    }

    fn refreshed(self: *State, root: *const types.DirEntry) !State {
        const list = try self.visibleItems();
        const selected = if (self.cursor < list.len) list[self.cursor].entry else null;
        var next = try State.init(self.allocator, root, self.scan_base_path);
        errdefer next.deinit();
        next.sort_mode = self.sort_mode;
        var restored: ?*const types.DirEntry = null;
        try next.restoreTree(self, self.root_stack.items[0], root, selected, &restored);
        for (try next.visibleItems(), 0..) |item, index| {
            if (item.entry == restored) {
                next.cursor = index;
                break;
            }
        }
        return next;
    }

    fn clearStatus(self: *State) void {
        self.status_len = 0;
    }

    fn statusMessage(self: *const State) ?[]const u8 {
        if (self.status_len == 0) return null;
        return self.status_buf[0..self.status_len];
    }

    fn setDeleteError(self: *State, err: anyerror, path: []const u8) void {
        const header = std.fmt.bufPrint(&self.status_buf, "delete failed ({s}): ", .{@errorName(err)}) catch {
            const fallback = "delete failed";
            @memcpy(self.status_buf[0..fallback.len], fallback);
            self.status_len = fallback.len;
            return;
        };
        const room = self.status_buf.len - header.len;
        const n = @min(path.len, room);
        @memcpy(self.status_buf[header.len..][0..n], path[0..n]);
        self.status_len = header.len + n;
    }

    fn deinit(self: *State) void {
        self.before_deletion.deinit(self.allocator);
        self.root_stack.deinit(self.allocator);
        self.expanded.deinit();
        self.deleted.deinit();
        self.sort_cache.deinit(self.allocator);
        self.items.deinit(self.allocator);
    }

    fn currentRoot(self: *const State) *const types.DirEntry {
        return self.root_stack.items[self.root_stack.items.len - 1];
    }

    fn invalidateItems(self: *State) void {
        self.items_valid = false;
    }

    /// キャッシュが無効なときだけフラットリストを作り直す。
    fn visibleItems(self: *State) ![]const Item {
        if (self.items_valid) return self.items.items;
        self.items.clearRetainingCapacity();
        try self.fillItems(&self.items);
        self.items_valid = true;
        return self.items.items;
    }

    fn clampCursor(self: *State) !void {
        const list = try self.visibleItems();
        if (list.len == 0) {
            self.cursor = 0;
        } else if (self.cursor >= list.len) {
            self.cursor = list.len - 1;
        }
    }

    /// フラットリストを構築して返す (呼び出し元が deinit する責任を持つ)
    fn buildList(self: *State) !std.ArrayList(Item) {
        var list: std.ArrayList(Item) = .{};
        errdefer list.deinit(self.allocator);
        try self.fillItems(&list);
        return list;
    }

    fn fillItems(self: *State, list: *std.ArrayList(Item)) !void {
        const root = self.currentRoot();
        const indices = try self.sort_cache.order(self.allocator, root, self.sort_mode);

        var visible: usize = 0;
        for (indices) |idx| {
            if (!self.deleted.contains(@intFromPtr(&root.children[idx]))) visible += 1;
        }

        var vi: usize = 0;
        for (indices) |idx| {
            const child = &root.children[idx];
            if (self.deleted.contains(@intFromPtr(child))) continue;
            vi += 1;
            try buildItemList(self.allocator, list, child, 0, vi == visible, &self.expanded, &self.deleted, self.sort_mode, null, &self.sort_cache);
        }
    }

    /// 現在ディレクトリの絶対パスをバッファに書き込み、スライスを返す。
    /// root_stack[0] = scan_base_path のルート
    /// root_stack[1..] = ドリルダウンした子ディレクトリ名
    fn buildCurrentPath(self: *const State, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
        var fbs = std.io.fixedBufferStream(buf);
        const w = fbs.writer();
        try w.writeAll(self.scan_base_path);
        for (self.root_stack.items[1..]) |entry| {
            try w.writeByte('/');
            try w.writeAll(entry.nameSlice());
        }
        return fbs.getWritten();
    }

    /// 選択中アイテムの削除対象パス。
    /// ドリルダウンした root_stack に加え、Enter で展開した祖先ディレクトリも含める。
    fn buildDeletePath(
        self: *const State,
        list: []const Item,
        index: usize,
        buf: *[std.fs.max_path_bytes]u8,
    ) ![]const u8 {
        const drilled = if (self.root_stack.items.len > 1) self.root_stack.items[1..] else &.{};
        return deleteTargetPath(self.scan_base_path, drilled, list, index, buf);
    }

    /// ルートから対象までの DirEntry。root_stack のあと、展開中の祖先、最後が対象。
    fn deleteChain(
        self: *const State,
        list: []const Item,
        index: usize,
        buf: *[256]*const types.DirEntry,
    ) ![]const *const types.DirEntry {
        var n: usize = 0;
        for (self.root_stack.items) |entry| {
            if (n >= buf.len) return error.NameTooLong;
            buf[n] = entry;
            n += 1;
        }
        var climb: [256]usize = undefined;
        var climb_len: usize = 0;
        var cursor: ?usize = index;
        while (cursor) |i| {
            if (climb_len >= climb.len) return error.NameTooLong;
            climb[climb_len] = i;
            climb_len += 1;
            cursor = list[i].parent_index;
        }
        while (climb_len > 0) {
            climb_len -= 1;
            if (n >= buf.len) return error.NameTooLong;
            buf[n] = list[climb[climb_len]].entry;
            n += 1;
        }
        return buf[0..n];
    }

    /// 選択中アイテムをファイルシステムから削除する。
    /// 失敗した項目は一覧に残し、フッタ用のエラーを残して false を返す。
    /// 成功時は削除済みにし、親とルートのサイズ・件数を減算して true を返す。
    fn deleteItem(self: *State, list: []const Item, index: usize) !bool {
        var full_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full_path = try self.buildDeletePath(list, index, &full_path_buf);

        var chain_buf: [256]*const types.DirEntry = undefined;
        const chain = self.deleteChain(list, index, &chain_buf) catch |err| {
            self.setDeleteError(err, full_path);
            return false;
        };
        if (chain.len < 2) {
            self.setDeleteError(error.FileNotFound, full_path);
            return false;
        }

        // スキャン時の dev/ino と、ルート fd から openat で辿った実体が一致するときだけ消す。
        var current = openScanRoot(self.scan_base_path, chain[0]) catch |err| {
            self.setDeleteError(err, full_path);
            return false;
        };
        defer current.close();

        var i: usize = 1;
        while (i + 1 < chain.len) : (i += 1) {
            const next = current.openDir(chain[i].nameSlice(), .{
                .iterate = true,
                .no_follow = true,
            }) catch |err| {
                self.setDeleteError(err, full_path);
                return false;
            };
            current.close();
            current = next;
            expectIdentity(current, chain[i]) catch |err| {
                self.setDeleteError(err, full_path);
                return false;
            };
        }

        // Keep the last measured totals even when deletion updates the live tree.
        for (chain[0 .. chain.len - 1]) |ancestor| {
            _ = try self.before_deletion.getOrPutValue(self.allocator, ancestor, ancestor.total_size);
        }
        const kind = deleteVerified(self.allocator, current, chain[chain.len - 1]) catch |err| {
            self.setDeleteError(err, full_path);
            return false;
        };

        try self.deleted.put(@intFromPtr(list[index].entry), {});
        self.applyRemoval(list, index, kind);
        self.clearStatus();
        return true;
    }

    /// 削除したエントリのサイズと件数を、展開中の親とドリルダウンの祖先から引く。
    fn applyRemoval(self: *State, list: []const Item, index: usize, kind: EntryKind) void {
        const entry = list[index].entry;
        const delta = SizeCounts{
            .size = entry.total_size,
            .files = switch (kind) {
                .file => entry.file_count +| 1,
                .dir => entry.file_count,
            },
            .dirs = switch (kind) {
                .dir => entry.dir_count +| 1,
                .file => entry.dir_count,
            },
        };

        var parent = list[index].parent_index;
        while (parent) |idx| {
            subtractCounts(list[idx].entry, delta);
            parent = list[idx].parent_index;
        }
        for (self.root_stack.items) |ancestor| {
            if (isListedAncestor(list, index, ancestor)) continue;
            subtractCounts(ancestor, delta);
        }
    }
};

const EntryKind = enum { file, dir };

const SizeCounts = struct {
    size: u64,
    files: u32,
    dirs: u32,
};

fn expectIdentity(dir: std.fs.Dir, entry: *const types.DirEntry) !void {
    const st = try posix.fstat(dir.fd);
    if (types.devToU64(st.dev) != entry.dev or types.inoToU64(st.ino) != entry.ino) {
        return error.NotSameFile;
    }
}

fn openScanRoot(path: []const u8, expected: *const types.DirEntry) !std.fs.Dir {
    var dir = try std.fs.openDirAbsolute(path, .{ .iterate = true, .no_follow = true });
    errdefer dir.close();
    try expectIdentity(dir, expected);
    return dir;
}

/// 親 fd から対象を openat し、スキャン時と同じ実体なら中身ごと消す。
/// シンボリックリンクは辿らない。
fn deleteVerified(allocator: std.mem.Allocator, parent: std.fs.Dir, entry: *const types.DirEntry) !EntryKind {
    const name = entry.nameSlice();
    var child = try parent.openDir(name, .{ .iterate = true, .no_follow = true });
    defer child.close();
    try expectIdentity(child, entry);
    try removeDirContents(allocator, child);

    const now = try posix.fstatat(parent.fd, name, posix.AT.SYMLINK_NOFOLLOW);
    if (types.devToU64(now.dev) != entry.dev or types.inoToU64(now.ino) != entry.ino) {
        return error.NotSameFile;
    }
    try posix.unlinkat(parent.fd, name, posix.AT.REMOVEDIR);
    return .dir;
}

fn removeDirContents(allocator: std.mem.Allocator, dir: std.fs.Dir) anyerror!void {
    var names: std.ArrayList([]u8) = .{};
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    var iter = dir.iterate();
    while (try iter.next()) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        try names.append(allocator, try allocator.dupe(u8, entry.name));
    }
    for (names.items) |name| {
        try removeOne(allocator, dir, name);
    }
}

fn removeOne(allocator: std.mem.Allocator, parent: std.fs.Dir, name: []const u8) anyerror!void {
    const st = try posix.fstatat(parent.fd, name, posix.AT.SYMLINK_NOFOLLOW);
    if (!posix.S.ISLNK(st.mode) and posix.S.ISDIR(st.mode)) {
        var child = try parent.openDir(name, .{ .iterate = true, .no_follow = true });
        defer child.close();
        try removeDirContents(allocator, child);
        try posix.unlinkat(parent.fd, name, posix.AT.REMOVEDIR);
        return;
    }
    try posix.unlinkat(parent.fd, name, 0);
}

fn subtractCounts(entry: *const types.DirEntry, delta: SizeCounts) void {
    // スキャン木は呼び出し側の可変メモリ。TUI は const 参照で保持している。
    const node = @constCast(entry);
    node.total_size = node.total_size -| delta.size;
    node.file_count = node.file_count -| delta.files;
    node.dir_count = node.dir_count -| delta.dirs;
}

fn isListedAncestor(list: []const Item, index: usize, entry: *const types.DirEntry) bool {
    var cursor = list[index].parent_index;
    while (cursor) |idx| {
        if (list[idx].entry == entry) return true;
        cursor = list[idx].parent_index;
    }
    return false;
}

// ─── レンダリング ─────────────────────────────────────────────────────────────

const PREFIX_VERT = "│   ";
const PREFIX_NONE = "    ";
const CONNECTOR_MID = "├── ";
const CONNECTOR_LAST = "└── ";

const TermSize = struct {
    rows: usize,
    cols: usize,
};

const Piece = struct {
    len: usize,
    width: usize,
};

const ellipsis = "…";

/// 東アジア幅が Wide / Fullwidth の文字は 2 桁。箱線や矢印は Ambiguous なので 1 桁。
fn isWide(cp: u21) bool {
    if (cp < 0x1100) return false;
    return cp <= 0x115f or
        cp == 0x2329 or cp == 0x232a or
        (cp >= 0x2e80 and cp <= 0xa4cf and cp != 0x303f) or
        (cp >= 0xac00 and cp <= 0xd7a3) or
        (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe10 and cp <= 0xfe19) or
        (cp >= 0xfe30 and cp <= 0xfe6f) or
        (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or
        (cp >= 0x1f300 and cp <= 0x1faff) or
        (cp >= 0x20000 and cp <= 0x3fffd);
}

fn nextPiece(text: []const u8, index: usize) Piece {
    if (index >= text.len) return .{ .len = 0, .width = 0 };
    if (term_safe.isControl(text[index])) return .{ .len = 1, .width = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(text[index]) catch {
        return .{ .len = 1, .width = 1 };
    };
    if (seq_len == 1 or index + seq_len > text.len) return .{ .len = 1, .width = 1 };
    const cp = std.unicode.utf8Decode(text[index..][0..seq_len]) catch {
        return .{ .len = 1, .width = 1 };
    };
    return .{ .len = seq_len, .width = if (isWide(cp)) 2 else 1 };
}

fn textWidth(text: []const u8) usize {
    var i: usize = 0;
    var width: usize = 0;
    while (i < text.len) {
        const piece = nextPiece(text, i);
        if (piece.len == 0) break;
        width += piece.width;
        i += piece.len;
    }
    return width;
}

/// CSI を幅 0 として、画面上の桁数を数える。
fn visibleWidth(text: []const u8) usize {
    var i: usize = 0;
    var width: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and (text[i] < 0x40 or text[i] > 0x7E)) i += 1;
            if (i < text.len) i += 1;
            continue;
        }
        const piece = nextPiece(text, i);
        if (piece.len == 0) break;
        width += piece.width;
        i += piece.len;
    }
    return width;
}

/// `text` を `cols` 桁以内で書く。制御文字は `?` にし、収まらないときは `…` で切る。
fn writeFit(writer: anytype, col: *usize, cols: usize, text: []const u8) !void {
    if (cols == 0 or col.* >= cols or text.len == 0) return;
    const remain = cols - col.*;
    const width = textWidth(text);
    if (width <= remain) {
        try term_safe.write(writer, text);
        col.* += width;
        return;
    }

    const budget = remain - 1;
    var i: usize = 0;
    var written: usize = 0;
    while (i < text.len) {
        const piece = nextPiece(text, i);
        if (piece.len == 0 or written + piece.width > budget) break;
        if (term_safe.isControl(text[i])) {
            try writer.writeByte('?');
        } else {
            try writer.writeAll(text[i..][0..piece.len]);
        }
        written += piece.width;
        i += piece.len;
    }
    try writer.writeAll(ellipsis);
    col.* += written + 1;
}

fn writeGrowth(writer: anytype, col: *usize, cols: usize, state: *const State, entry: *const types.DirEntry) !void {
    const baseline = &state.sort_cache.baseline;
    if (baseline.count() == 0) return;
    const delta = growth(entry, baseline);
    var buf: [16]u8 = undefined;
    try writeFit(writer, col, cols, if (delta < 0) " -" else if (delta > 0) " +" else " ");
    try writeFit(writer, col, cols, size_fmt.fmt(&buf, @intCast(@abs(delta))));
}

fn writeSized(writer: anytype, col: *usize, cols: usize, size_str: []const u8) !void {
    const width = size_fmt.display_width;
    if (size_str.len < width) {
        const spaces = "         ";
        try writeFit(writer, col, cols, spaces[0 .. width - size_str.len]);
    }
    try writeFit(writer, col, cols, size_str);
}

/// 祖先が末尾でない段だけ縦線を引く。末尾の段は空白で縦線を切る。
fn writeIndent(writer: anytype, col: *usize, cols: usize, list: []const Item, index: usize) !void {
    var last_flags: [256]bool = undefined;
    var n: usize = 0;
    var cursor = list[index].parent_index;
    while (cursor) |parent| {
        if (n >= last_flags.len) break;
        last_flags[n] = list[parent].is_last;
        n += 1;
        cursor = list[parent].parent_index;
    }
    var depth = n;
    while (depth > 0) {
        depth -= 1;
        const cont = if (last_flags[depth]) PREFIX_NONE else PREFIX_VERT;
        try writeFit(writer, col, cols, cont);
    }
}

/// ヘッダ 4 行、フッタ 2 行、状態行、削除確認 2 行を除いた本文の行数。
fn contentRowBudget(term_rows: usize, state: *const State, list_len: usize) usize {
    const header_lines: usize = 4;
    const footer_lines: usize = 2;
    var chrome = header_lines + footer_lines;
    if (state.statusMessage() != null) chrome += 1;
    if (state.confirm_delete and list_len > 0) chrome += 2;
    if (term_rows <= chrome) return 0;
    return term_rows - chrome;
}

/// 現在の状態を画面に描画する
fn render(writer: anytype, state: *const State, list: []const Item, term: TermSize) !void {
    try writer.writeAll(esc.clear_screen ++ esc.cursor_home);

    // キー案内は 80 列に収まる長さにする。狭い端末ではさらに切る。
    var col: usize = 0;
    try writer.writeAll(esc.bold ++ esc.fg_cyan);
    try writeFit(writer, &col, term.cols, " sz");
    try writer.writeAll(esc.reset);
    var header_buf: [160]u8 = undefined;
    const keys = std.fmt.bufPrint(
        &header_buf,
        "  [r] rescan [s] sort:{s} [q/^C] quit [d] del [Enter] expand [←→] drill [jk] nav",
        .{state.sort_mode.label()},
    ) catch "  [q/^C] quit";
    try writeFit(writer, &col, term.cols, keys);
    try writer.writeByte('\n');

    // ドリルダウンした経路を出す。ルート名だけだと今いる場所が分からない。
    const root = state.currentRoot();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const current_path = state.buildCurrentPath(&path_buf) catch root.nameSlice();
    col = 0;
    try writer.writeAll(esc.dim);
    try writeFit(writer, &col, term.cols, " Path: ");
    try writeFit(writer, &col, term.cols, current_path);
    try writer.writeAll(esc.reset);
    try writer.writeByte('\n');

    var root_size_buf: [16]u8 = undefined;
    const root_size_str = size_fmt.fmt(&root_size_buf, root.total_size);
    col = 0;
    try writeFit(writer, &col, term.cols, "  ");
    try writeSized(writer, &col, term.cols, root_size_str);
    try writeGrowth(writer, &col, term.cols, state, root);
    try writeFit(writer, &col, term.cols, "  ");
    try writeFit(writer, &col, term.cols, root.nameSlice());
    try writer.writeByte('\n');
    try writer.writeByte('\n');

    const content_rows = contentRowBudget(term.rows, state, list.len);
    const offset: usize = if (content_rows == 0 or state.cursor < content_rows)
        0
    else
        state.cursor - content_rows + 1;

    var row: usize = 0;
    for (list, 0..) |item, idx| {
        if (idx < offset) continue;
        if (row >= content_rows) break;

        const is_cursor = (idx == state.cursor);
        const connector = if (item.is_last) CONNECTOR_LAST else CONNECTOR_MID;
        var size_buf: [16]u8 = undefined;
        const size_str = size_fmt.fmt(&size_buf, item.entry.total_size);
        const has_children = item.entry.children.len > 0;
        const indicator: []const u8 = if (has_children)
            if (item.expanded) "▼ " else "▶ "
        else
            "  ";

        col = 0;
        if (is_cursor) {
            try writer.writeAll(esc.bg_blue ++ esc.fg_white ++ esc.bold);
        }
        try writeFit(writer, &col, term.cols, "  ");
        try writeIndent(writer, &col, term.cols, list, idx);
        try writeFit(writer, &col, term.cols, connector);
        try writeFit(writer, &col, term.cols, indicator);
        try writeSized(writer, &col, term.cols, size_str);
        try writeGrowth(writer, &col, term.cols, state, item.entry);
        try writeFit(writer, &col, term.cols, "  ");
        try writeFit(writer, &col, term.cols, item.entry.nameSlice());
        if (is_cursor) {
            try writer.writeAll(esc.reset);
        }
        try writer.writeByte('\n');
        row += 1;
    }

    var foot_buf: [64]u8 = undefined;
    const foot = if (state.root_stack.items.len > 1)
        std.fmt.bufPrint(&foot_buf, "  {d} items  (depth {d})", .{ list.len, state.root_stack.items.len - 1 }) catch "  items"
    else
        std.fmt.bufPrint(&foot_buf, "  {d} items", .{list.len}) catch "  items";
    try writer.writeByte('\n');
    col = 0;
    try writer.writeAll(esc.dim);
    try writeFit(writer, &col, term.cols, foot);
    try writer.writeAll(esc.reset);
    try writer.writeByte('\n');

    if (state.statusMessage()) |msg| {
        col = 0;
        try writer.writeAll(esc.bold ++ esc.fg_red);
        try writeFit(writer, &col, term.cols, "  ");
        try writeFit(writer, &col, term.cols, msg);
        try writer.writeAll(esc.reset);
        try writer.writeByte('\n');
    }

    // 削除確認。パスが長くても案内ごと 1 行に収める。
    if (state.confirm_delete and list.len > 0) {
        const item = list[@min(state.cursor, list.len - 1)];
        var delete_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const delete_path = state.buildDeletePath(list, @min(state.cursor, list.len - 1), &delete_path_buf) catch item.entry.nameSlice();
        var confirm_size_buf: [16]u8 = undefined;
        const confirm_size = size_fmt.fmt(&confirm_size_buf, item.entry.total_size);
        var suf_buf: [32]u8 = undefined;
        const suffix = std.fmt.bufPrint(&suf_buf, " ({s})? [y/N] ", .{confirm_size}) catch " ? [y/N] ";
        const suffix_width = textWidth(suffix);
        const path_limit = if (term.cols > suffix_width) term.cols - suffix_width else 0;

        try writer.writeByte('\n');
        col = 0;
        try writer.writeAll(esc.bold ++ esc.fg_red);
        try writeFit(writer, &col, path_limit, "  Delete ");
        try writeFit(writer, &col, path_limit, delete_path);
        try writeFit(writer, &col, term.cols, suffix);
        try writer.writeAll(esc.reset);
    }
}

// ─── ターミナルサイズ取得 ──────────────────────────────────────────────────────

fn getTerminalSize() TermSize {
    // TIOCGWINSZ で行数と列数を取る。失敗時は 24x80。
    const winsize_t = extern struct {
        ws_row: u16,
        ws_col: u16,
        ws_xpixel: u16,
        ws_ypixel: u16,
    };
    var ws: winsize_t = undefined;
    const builtin = @import("builtin");
    const ok = if (comptime builtin.os.tag == .linux) blk: {
        // Linux: TIOCGWINSZ = 0x5413、直接 syscall を使用 (libc 不要)
        const ret = std.os.linux.ioctl(STDOUT_FD, 0x5413, @intFromPtr(&ws));
        break :blk ret == 0;
    } else blk: {
        // macOS/Darwin: TIOCGWINSZ = 0x40087468
        const ret = std.c.ioctl(STDOUT_FD, @as(u32, 0x40087468), &ws);
        break :blk ret == 0;
    };
    if (!ok or ws.ws_row == 0 or ws.ws_col == 0) return .{ .rows = 24, .cols = 80 };
    return .{ .rows = ws.ws_row, .cols = ws.ws_col };
}

fn getTerminalRows() usize {
    return getTerminalSize().rows;
}

// ─── メインループ ─────────────────────────────────────────────────────────────

/// TUIモードを起動してユーザー操作を処理する。
/// `root` はスキャン済みの DirEntry ルート。
/// `scan_path` はスキャン対象パス (絶対・相対どちらでも可)。
pub fn run(allocator: std.mem.Allocator, root: *const types.DirEntry, scan_path: []const u8, rescan: anytype) !void {
    // スキャンパスを絶対パスに解決 (失敗時はそのまま使う)
    var base_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_path = std.fs.cwd().realpath(scan_path, &base_path_buf) catch scan_path;

    // SIGWINCH ハンドラを設定 (ターミナルリサイズ対応)
    setupSigWinch();

    try enterRawMode();
    defer restoreTerminal();
    input_parser = .{};

    // 代替スクリーンに入る。終了時に起動前の画面へ戻すため、ここでは主画面を消さない。
    try std.fs.File.stdout().writeAll(esc.enter_screen);

    var active = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer active.deinit();
    var state = try State.init(std.heap.smp_allocator, root, base_path);
    defer state.deinit();

    // フレームバッファ: 1フレーム分の出力を溜めてから一括出力することでちらつきを防ぐ
    var frame_buf: std.ArrayList(u8) = .{};
    defer frame_buf.deinit(allocator);

    while (true) {
        const list = try state.visibleItems();

        const term = getTerminalSize();
        frame_buf.clearRetainingCapacity();
        try render(frame_buf.writer(allocator), &state, list, term);
        try std.fs.File.stdout().writeAll(frame_buf.items);

        const key = try readKey();

        // Ctrl-C は確認ダイアログのキャンセルにせず、TUI ごと終了する。
        if (shouldLeaveTui(key, state.confirm_delete)) break;

        // 表示済みのエラーは次の操作で消す。削除に失敗したときは直後に再設定する。
        if (key != .unknown) state.clearStatus();

        // ─── 削除確認モード中のキー処理 ─────────────────────────────────────
        if (state.confirm_delete) {
            switch (key) {
                .confirm_yes => {
                    state.confirm_delete = false;
                    if (list.len > 0) {
                        const removed = try state.deleteItem(list, state.cursor);
                        if (removed) {
                            // 親のサイズが変わるので、ソート順も一覧も作り直す。
                            state.sort_cache.clear(state.allocator);
                            state.invalidateItems();
                            try state.clampCursor();
                        }
                    }
                },
                // y 以外はすべてキャンセル
                else => {
                    state.confirm_delete = false;
                },
            }
            continue;
        }

        // ─── 通常モードのキー処理 ────────────────────────────────────────────
        switch (key) {
            .quit, .ctrl_c => break,

            .up, .down, .home, .end, .page_up, .page_down => {
                const page = contentRowBudget(term.rows, &state, list.len);
                state.cursor = cursorAfter(state.cursor, list.len, key, page);
            },

            .enter => {
                if (list.len == 0) continue;
                const item = list[state.cursor];
                if (item.entry.children.len == 0) continue;

                const key_val = @intFromPtr(item.entry);
                if (state.expanded.contains(key_val)) {
                    // 展開済み → 折りたたむ
                    _ = state.expanded.remove(key_val);
                } else {
                    // 未展開 → 展開する
                    try state.expanded.put(key_val, {});
                }
                state.invalidateItems();
                try state.clampCursor();
            },

            .right => {
                // ドリルダウン: 選択中のエントリをルートに変更
                if (list.len == 0) continue;
                const item = list[state.cursor];
                if (item.entry.children.len == 0) continue;
                try state.root_stack.append(state.allocator, item.entry);
                state.cursor = 0;
                state.expanded.clearRetainingCapacity();
                state.invalidateItems();
            },

            .left => {
                // 上位ディレクトリに戻る
                if (state.root_stack.items.len > 1) {
                    _ = state.root_stack.pop();
                    state.cursor = 0;
                    state.expanded.clearRetainingCapacity();
                    state.invalidateItems();
                }
            },

            .sort => {
                // ソートモードをサイクル: size → name → files → growth → size
                state.sort_mode = state.sort_mode.next();
                if (state.sort_mode == .growth and state.sort_cache.baseline.count() == 0) state.sort_mode = .size;
                state.cursor = 0;
                state.invalidateItems();
            },

            .delete => {
                // 削除確認ダイアログを表示
                if (list.len > 0) {
                    state.confirm_delete = true;
                }
            },

            .rescan => {
                var pending = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                errdefer pending.deinit();
                const fresh = try pending.allocator().create(types.DirEntry);
                fresh.* = rescan.read(pending.allocator(), base_path) catch |err| {
                    if (err == error.LimitExceeded) return err;
                    pending.deinit();
                    const msg = try std.fmt.bufPrint(&state.status_buf, "Rescan failed: {s}", .{@errorName(err)});
                    state.status_len = msg.len;
                    continue;
                };
                const next = try state.refreshed(fresh);
                state.deinit();
                active.deinit();
                active = pending;
                state = next;
            },

            .confirm_yes, .confirm_no, .escape, .unknown => {},
        }
    }
}

// ─── tests ───────────────────────────────────────────────────────────────────

fn makeEntry(name: []const u8, total_size: u64, children: []types.DirEntry) types.DirEntry {
    return types.DirEntry{
        .name = name.ptr,
        .name_len = @intCast(name.len),
        .total_size = total_size,
        .file_count = 0,
        .dir_count = 0,
        .children = children,
        .depth = 0,
    };
}

/// 開いているディレクトリの dev/ino をエントリへ書く。無い子は飛ばす。
fn stampTree(entry: *types.DirEntry, dir: std.fs.Dir) !void {
    const st = try posix.fstat(dir.fd);
    entry.dev = types.devToU64(st.dev);
    entry.ino = types.inoToU64(st.ino);
    for (entry.children) |*child| {
        var child_dir = dir.openDir(child.nameSlice(), .{}) catch continue;
        defer child_dir.close();
        try stampTree(child, child_dir);
    }
}

test "buildItemList: flat entries (no expansion)" {
    const allocator = std.testing.allocator;
    var children = [_]types.DirEntry{
        makeEntry("a", 100, &.{}),
        makeEntry("b", 200, &.{}),
    };
    const root = makeEntry(".", 300, &children);
    var expanded = std.AutoHashMap(usize, void).init(allocator);
    defer expanded.deinit();
    var deleted = std.AutoHashMap(usize, void).init(allocator);
    defer deleted.deinit();

    var list: std.ArrayList(Item) = .{};
    defer list.deinit(allocator);

    for (root.children, 0..) |*child, i| {
        try buildItemList(allocator, &list, child, 0, i == root.children.len - 1, &expanded, &deleted, .size, null, null);
    }

    // 展開なしなので a, b の2項目のみ
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    // サイズ降順ソートなので b(200) が先 (ただしここでは親ループで追加しているため順序は元のまま)
    try std.testing.expectEqualStrings("a", list.items[0].entry.nameSlice());
    try std.testing.expectEqualStrings("b", list.items[1].entry.nameSlice());
}

test "buildItemList: expanded entry shows children" {
    const allocator = std.testing.allocator;
    var grandchildren = [_]types.DirEntry{
        makeEntry("child1", 50, &.{}),
    };
    var children = [_]types.DirEntry{
        makeEntry("parent", 150, &grandchildren),
    };
    const root = makeEntry(".", 150, &children);
    var expanded = std.AutoHashMap(usize, void).init(allocator);
    defer expanded.deinit();
    var deleted = std.AutoHashMap(usize, void).init(allocator);
    defer deleted.deinit();

    // parent を展開済みとしてマーク
    try expanded.put(@intFromPtr(&children[0]), {});

    var list: std.ArrayList(Item) = .{};
    defer list.deinit(allocator);

    for (root.children, 0..) |*child, i| {
        try buildItemList(allocator, &list, child, 0, i == root.children.len - 1, &expanded, &deleted, .size, null, null);
    }

    // parent + child1 の2項目
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("parent", list.items[0].entry.nameSlice());
    try std.testing.expect(list.items[0].expanded);
    try std.testing.expectEqualStrings("child1", list.items[1].entry.nameSlice());
}

test "buildItemList: deleted entry is skipped" {
    const allocator = std.testing.allocator;
    var children = [_]types.DirEntry{
        makeEntry("a", 100, &.{}),
        makeEntry("b", 200, &.{}),
    };
    const root = makeEntry(".", 300, &children);
    var expanded = std.AutoHashMap(usize, void).init(allocator);
    defer expanded.deinit();
    var deleted = std.AutoHashMap(usize, void).init(allocator);
    defer deleted.deinit();

    // b を削除済みとしてマーク
    try deleted.put(@intFromPtr(&children[1]), {});

    var list: std.ArrayList(Item) = .{};
    defer list.deinit(allocator);

    for (root.children, 0..) |*child, i| {
        if (deleted.contains(@intFromPtr(child))) continue;
        try buildItemList(allocator, &list, child, 0, i == root.children.len - 1, &expanded, &deleted, .size, null, null);
    }

    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqualStrings("a", list.items[0].entry.nameSlice());
}

test "sortedChildIndices: size descending" {
    const allocator = std.testing.allocator;
    const children = [_]types.DirEntry{
        makeEntry("small", 10, &.{}),
        makeEntry("large", 100, &.{}),
        makeEntry("mid", 50, &.{}),
    };
    const indices = try sortedChildIndices(allocator, &children, .size);
    defer allocator.free(indices);

    try std.testing.expectEqual(@as(usize, 1), indices[0]); // large
    try std.testing.expectEqual(@as(usize, 2), indices[1]); // mid
    try std.testing.expectEqual(@as(usize, 0), indices[2]); // small
}

test "sortedChildIndices: name ascending" {
    const allocator = std.testing.allocator;
    const children = [_]types.DirEntry{
        makeEntry("c", 30, &.{}),
        makeEntry("a", 10, &.{}),
        makeEntry("b", 20, &.{}),
    };
    const indices = try sortedChildIndices(allocator, &children, .name);
    defer allocator.free(indices);

    try std.testing.expectEqualStrings("a", children[indices[0]].nameSlice());
    try std.testing.expectEqualStrings("b", children[indices[1]].nameSlice());
    try std.testing.expectEqualStrings("c", children[indices[2]].nameSlice());
}

test "SortMode: next cycles correctly" {
    try std.testing.expectEqual(SortMode.name, SortMode.size.next());
    try std.testing.expectEqual(SortMode.file_count, SortMode.name.next());
    try std.testing.expectEqual(SortMode.growth, SortMode.file_count.next());
    try std.testing.expectEqual(SortMode.size, SortMode.growth.next());
}

test "State: init and currentRoot" {
    const allocator = std.testing.allocator;
    const root = makeEntry(".", 0, &.{});
    var state = try State.init(allocator, &root, ".");
    defer state.deinit();

    try std.testing.expectEqualStrings(".", state.currentRoot().nameSlice());
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
    try std.testing.expectEqual(SortMode.size, state.sort_mode);
    try std.testing.expect(!state.confirm_delete);
}

test "State: visible list stays cached until expansion changes" {
    const allocator = std.testing.allocator;
    var grandchildren = [_]types.DirEntry{
        makeEntry("child", 5, &.{}),
    };
    var children = [_]types.DirEntry{
        makeEntry("parent", 5, &grandchildren),
    };
    const root = makeEntry(".", 5, &children);
    var state = try State.init(allocator, &root, ".");
    defer state.deinit();

    const before = (try state.visibleItems()).len;
    try std.testing.expectEqual(@as(usize, 1), before);
    try std.testing.expectEqual(before, (try state.visibleItems()).len);

    try state.expanded.put(@intFromPtr(&children[0]), {});
    try std.testing.expectEqual(before, (try state.visibleItems()).len);

    state.invalidateItems();
    try std.testing.expectEqual(@as(usize, 2), (try state.visibleItems()).len);
}

test "State: sort indices are reused until the sort mode changes" {
    const allocator = std.testing.allocator;
    var children = [_]types.DirEntry{
        makeEntry("b", 20, &.{}),
        makeEntry("a", 10, &.{}),
    };
    const root = makeEntry(".", 30, &children);
    var state = try State.init(allocator, &root, ".");
    defer state.deinit();

    var first = try state.buildList();
    defer first.deinit(allocator);
    try std.testing.expectEqualStrings("b", first.items[0].entry.nameSlice());
    const key = @intFromPtr(&root);
    const cached_ptr = state.sort_cache.entries.get(key).?.ptr;

    var second = try state.buildList();
    defer second.deinit(allocator);
    try std.testing.expectEqual(cached_ptr, state.sort_cache.entries.get(key).?.ptr);
    try std.testing.expectEqualStrings("b", second.items[0].entry.nameSlice());

    state.sort_mode = .name;
    var by_name = try state.buildList();
    defer by_name.deinit(allocator);
    try std.testing.expectEqualStrings("a", by_name.items[0].entry.nameSlice());
    const name_ptr = state.sort_cache.entries.get(key).?.ptr;
    var by_name_again = try state.buildList();
    defer by_name_again.deinit(allocator);
    try std.testing.expectEqual(name_ptr, state.sort_cache.entries.get(key).?.ptr);
    try std.testing.expectEqualStrings("a", by_name_again.items[0].entry.nameSlice());
}

test "State: drill-down and back" {
    const allocator = std.testing.allocator;
    var children = [_]types.DirEntry{
        makeEntry("sub", 100, &.{}),
    };
    const root = makeEntry(".", 100, &children);
    var state = try State.init(allocator, &root, ".");
    defer state.deinit();

    // ドリルダウン
    try state.root_stack.append(allocator, &children[0]);
    try std.testing.expectEqualStrings("sub", state.currentRoot().nameSlice());
    try std.testing.expectEqual(@as(usize, 2), state.root_stack.items.len);

    // 戻る
    _ = state.root_stack.pop();
    try std.testing.expectEqualStrings(".", state.currentRoot().nameSlice());
    try std.testing.expectEqual(@as(usize, 1), state.root_stack.items.len);
}

test "getTerminalRows: returns positive row count" {
    const rows = getTerminalRows();
    try std.testing.expect(rows > 0);
}

fn findItem(list: []const Item, depth: u32, name: []const u8) ?usize {
    for (list, 0..) |item, i| {
        if (item.depth == depth and std.mem.eql(u8, item.entry.nameSlice(), name)) return i;
    }
    return null;
}

test "State: expanded child delete path includes ancestors" {
    const allocator = std.testing.allocator;
    // demo/a/src と demo/src が並ぶ。展開した子の src を消すパスは親 a を含む。
    var a_children = [_]types.DirEntry{
        makeEntry("src", 2_000_000, &.{}),
    };
    var root_children = [_]types.DirEntry{
        makeEntry("a", 2_000_000, &a_children),
        makeEntry("src", 100, &.{}),
    };
    const root = makeEntry("demo", 2_000_100, &root_children);
    var state = try State.init(allocator, &root, "/demo");
    defer state.deinit();

    try state.expanded.put(@intFromPtr(&root_children[0]), {});
    var list = try state.buildList();
    defer list.deinit(allocator);

    const child = findItem(list.items, 1, "src") orelse return error.TestUnexpectedResult;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try state.buildDeletePath(list.items, child, &buf);
    try std.testing.expectEqualStrings("/demo/a/src", path);

    const root_src = findItem(list.items, 0, "src") orelse return error.TestUnexpectedResult;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = try state.buildDeletePath(list.items, root_src, &root_buf);
    try std.testing.expectEqualStrings("/demo/src", root_path);
}

test "State: expanded grandchild delete path includes every ancestor" {
    const allocator = std.testing.allocator;
    var b_children = [_]types.DirEntry{
        makeEntry("src", 30, &.{}),
    };
    var a_children = [_]types.DirEntry{
        makeEntry("b", 30, &b_children),
    };
    var root_children = [_]types.DirEntry{
        makeEntry("a", 30, &a_children),
        makeEntry("src", 10, &.{}),
    };
    const root = makeEntry("demo", 40, &root_children);
    var state = try State.init(allocator, &root, "/demo");
    defer state.deinit();

    try state.expanded.put(@intFromPtr(&root_children[0]), {});
    try state.expanded.put(@intFromPtr(&a_children[0]), {});
    var list = try state.buildList();
    defer list.deinit(allocator);

    const grandchild = findItem(list.items, 2, "src") orelse return error.TestUnexpectedResult;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try state.buildDeletePath(list.items, grandchild, &buf);
    try std.testing.expectEqualStrings("/demo/a/b/src", path);
}

test "deleteTargetPath: expanded names and drill-down prefix stay distinct" {
    const src_child = makeEntry("src", 30, &.{});
    const b = makeEntry("b", 30, &.{});
    const a = makeEntry("a", 30, &.{});
    const src_root = makeEntry("src", 10, &.{});
    const expanded = [_]Item{
        .{ .entry = &a, .depth = 0, .is_last = false, .expanded = true, .parent_index = null },
        .{ .entry = &b, .depth = 1, .is_last = true, .expanded = true, .parent_index = 0 },
        .{ .entry = &src_child, .depth = 2, .is_last = true, .expanded = false, .parent_index = 1 },
        .{ .entry = &src_root, .depth = 0, .is_last = true, .expanded = false, .parent_index = null },
    };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("/demo/a/b/src", try deleteTargetPath("/demo", &.{}, &expanded, 2, &buf));
    try std.testing.expectEqualStrings("/demo/src", try deleteTargetPath("/demo", &.{}, &expanded, 3, &buf));

    // ドリルダウン後のリストに a は含まれない。a は prefix として一度だけ入る。
    const drilled_items = [_]Item{
        .{ .entry = &b, .depth = 0, .is_last = true, .expanded = true, .parent_index = null },
        .{ .entry = &src_child, .depth = 1, .is_last = true, .expanded = false, .parent_index = 0 },
    };
    const drilled = [_]*const types.DirEntry{&a};
    try std.testing.expectEqualStrings("/demo/a/b/src", try deleteTargetPath("/demo", &drilled, &drilled_items, 1, &buf));
}

test "State: drill-down plus expanded child delete path" {
    const allocator = std.testing.allocator;
    var b_children = [_]types.DirEntry{
        makeEntry("src", 30, &.{}),
    };
    var a_children = [_]types.DirEntry{
        makeEntry("b", 30, &b_children),
    };
    var root_children = [_]types.DirEntry{
        makeEntry("a", 30, &a_children),
    };
    const root = makeEntry("demo", 30, &root_children);
    var state = try State.init(allocator, &root, "/demo");
    defer state.deinit();

    try state.root_stack.append(allocator, &root_children[0]);
    try state.expanded.put(@intFromPtr(&a_children[0]), {});
    var list = try state.buildList();
    defer list.deinit(allocator);

    const child = findItem(list.items, 1, "src") orelse return error.TestUnexpectedResult;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try state.buildDeletePath(list.items, child, &buf);
    try std.testing.expectEqualStrings("/demo/a/b/src", path);
}

test "deleteItem: expanded child removes that directory, not a same-named root entry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("a/src");
    try tmp.dir.makePath("src");
    {
        var nested = try tmp.dir.openDir("a/src", .{});
        defer nested.close();
        const f = try nested.createFile("big", .{});
        defer f.close();
        try f.writeAll("x");
    }
    {
        var sibling = try tmp.dir.openDir("src", .{});
        defer sibling.close();
        const f = try sibling.createFile("IMPORTANT.txt", .{});
        defer f.close();
        try f.writeAll("keep");
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmp.dir.realpath(".", &path_buf);

    var a_children = [_]types.DirEntry{
        makeEntry("src", 2_000_000, &.{}),
    };
    var root_children = [_]types.DirEntry{
        makeEntry("a", 2_000_000, &a_children),
        makeEntry("src", 100, &.{}),
    };
    var root = makeEntry("demo", 2_000_100, &root_children);
    {
        var base_dir = try std.fs.openDirAbsolute(base, .{});
        defer base_dir.close();
        try stampTree(&root, base_dir);
    }
    var state = try State.init(allocator, &root, base);
    defer state.deinit();

    try state.expanded.put(@intFromPtr(&root_children[0]), {});
    var list = try state.buildList();
    defer list.deinit(allocator);

    const child = findItem(list.items, 1, "src") orelse return error.TestUnexpectedResult;
    try std.testing.expect(try state.deleteItem(list.items, child));

    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir("a/src", .{}));
    var kept = try tmp.dir.openDir("src", .{});
    defer kept.close();
    const important = try kept.openFile("IMPORTANT.txt", .{});
    important.close();
}

test "State: buildCurrentPath with drill-down" {
    const allocator = std.testing.allocator;
    var children = [_]types.DirEntry{
        makeEntry("subdir", 100, &.{}),
    };
    const root = makeEntry("myroot", 100, &children);
    var state = try State.init(allocator, &root, "/base/path");
    defer state.deinit();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path0 = try state.buildCurrentPath(&buf);
    try std.testing.expectEqualStrings("/base/path", path0);

    // ドリルダウン後
    try state.root_stack.append(allocator, &children[0]);
    const path1 = try state.buildCurrentPath(&buf);
    try std.testing.expectEqualStrings("/base/path/subdir", path1);
}

fn renderFrame(
    allocator: std.mem.Allocator,
    state: *const State,
    list: []const Item,
    rows: usize,
    cols: usize,
) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(allocator);
    try render(out.writer(allocator), state, list, .{ .rows = rows, .cols = cols });
    return out;
}

fn renderToString(allocator: std.mem.Allocator, state: *const State, list: []const Item) !std.ArrayList(u8) {
    return renderFrame(allocator, state, list, 24, 80);
}

fn renderedRows(text: []const u8) usize {
    if (text.len == 0) return 0;
    var rows: usize = 0;
    for (text) |byte| {
        if (byte == '\n') rows += 1;
    }
    if (text[text.len - 1] != '\n') rows += 1;
    return rows;
}

fn linesFit(text: []const u8, cols: usize) bool {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i == text.len or text[i] == '\n') {
            if (visibleWidth(text[start..i]) > cols) return false;
            start = i + 1;
            if (i == text.len) break;
        }
    }
    return true;
}

fn lineContaining(text: []const u8, needle: []const u8) ?[]const u8 {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i == text.len or text[i] == '\n') {
            const line = text[start..i];
            if (std.mem.indexOf(u8, line, needle) != null) return line;
            start = i + 1;
            if (i == text.len) break;
        }
    }
    return null;
}

test "deleteItem: missing path stays listed and reports the error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmp.dir.realpath(".", &path_buf);

    var ghost = makeEntry("ghost", 50, &.{});
    ghost.file_count = 2;
    ghost.dir_count = 1;
    var children = [_]types.DirEntry{ghost};
    var root = makeEntry("demo", 50, &children);
    root.file_count = 2;
    root.dir_count = 2;
    {
        var base_dir = try std.fs.openDirAbsolute(base, .{});
        defer base_dir.close();
        try stampTree(&root, base_dir);
    }

    var state = try State.init(allocator, &root, base);
    defer state.deinit();

    var list = try state.buildList();
    defer list.deinit(allocator);

    try std.testing.expect(!try state.deleteItem(list.items, 0));
    try std.testing.expect(!state.deleted.contains(@intFromPtr(&children[0])));
    try std.testing.expectEqual(@as(u64, 50), root.total_size);
    try std.testing.expectEqual(@as(u32, 2), root.file_count);
    try std.testing.expectEqual(@as(u32, 2), root.dir_count);
    try std.testing.expectEqual(@as(u64, 50), children[0].total_size);

    var again = try state.buildList();
    defer again.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), again.items.len);
    try std.testing.expectEqualStrings("ghost", again.items[0].entry.nameSlice());

    var rendered = try renderToString(allocator, &state, again.items);
    defer rendered.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "delete failed (FileNotFound):") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "ghost") != null);
}

/// root はディレクトリの書き込みビットを無視して削除できる。
fn runningAsRoot() bool {
    if (comptime @import("builtin").os.tag == .windows) return false;
    return posix.geteuid() == 0;
}

test "deleteItem: permission failure keeps the directory and reports the error" {
    if (runningAsRoot()) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("locked/victim");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmp.dir.realpath(".", &path_buf);
    defer posix.fchmodat(tmp.dir.fd, "locked", 0o755, 0) catch {};

    var victim = makeEntry("victim", 10, &.{});
    victim.file_count = 1;
    var locked_children = [_]types.DirEntry{victim};
    var locked = makeEntry("locked", 10, &locked_children);
    locked.file_count = 1;
    locked.dir_count = 1;
    var root_children = [_]types.DirEntry{locked};
    var root = makeEntry("demo", 10, &root_children);
    root.file_count = 1;
    root.dir_count = 2;
    {
        var base_dir = try std.fs.openDirAbsolute(base, .{});
        defer base_dir.close();
        try stampTree(&root, base_dir);
    }
    // 親ディレクトリを書き込み不可にして、削除が AccessDenied になるようにする。
    try posix.fchmodat(tmp.dir.fd, "locked", 0o555, 0);

    var state = try State.init(allocator, &root, base);
    defer state.deinit();
    try state.expanded.put(@intFromPtr(&root_children[0]), {});

    var list = try state.buildList();
    defer list.deinit(allocator);
    const idx = findItem(list.items, 1, "victim") orelse return error.TestUnexpectedResult;

    try std.testing.expect(!try state.deleteItem(list.items, idx));
    try std.testing.expect(!state.deleted.contains(@intFromPtr(&locked_children[0])));
    try std.testing.expectEqual(@as(u64, 10), root.total_size);
    try std.testing.expectEqual(@as(u32, 1), root.file_count);
    try std.testing.expectEqual(@as(u32, 2), root.dir_count);
    try std.testing.expectEqual(@as(u64, 10), root_children[0].total_size);
    try std.testing.expectEqual(@as(u32, 1), root_children[0].dir_count);

    var still = try tmp.dir.openDir("locked/victim", .{});
    still.close();

    var rendered = try renderToString(allocator, &state, list.items);
    defer rendered.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "delete failed (AccessDenied):") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "victim") != null);
}

test "deleteItem: success subtracts size and counts from parent and root" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("a/b/c");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmp.dir.realpath(".", &path_buf);

    var grandchild = makeEntry("c", 20, &.{});
    grandchild.file_count = 1;
    var b_children = [_]types.DirEntry{grandchild};
    var b = makeEntry("b", 50, &b_children);
    b.file_count = 2;
    b.dir_count = 1;
    var a_children = [_]types.DirEntry{b};
    var a = makeEntry("a", 80, &a_children);
    a.file_count = 3;
    a.dir_count = 2;
    var root_children = [_]types.DirEntry{a};
    var root = makeEntry("demo", 100, &root_children);
    root.file_count = 4;
    root.dir_count = 3;
    {
        var base_dir = try std.fs.openDirAbsolute(base, .{});
        defer base_dir.close();
        try stampTree(&root, base_dir);
    }

    var state = try State.init(allocator, &root, base);
    defer state.deinit();
    try state.expanded.put(@intFromPtr(&root_children[0]), {});
    try state.expanded.put(@intFromPtr(&a_children[0]), {});

    var list = try state.buildList();
    defer list.deinit(allocator);
    const idx = findItem(list.items, 2, "c") orelse return error.TestUnexpectedResult;

    try std.testing.expect(try state.deleteItem(list.items, idx));
    try std.testing.expect(state.deleted.contains(@intFromPtr(&b_children[0])));
    try std.testing.expectEqual(@as(usize, 0), state.status_len);

    // b: 50-20, files 2-1, dirs 1-1
    try std.testing.expectEqual(@as(u64, 30), a_children[0].total_size);
    try std.testing.expectEqual(@as(u32, 1), a_children[0].file_count);
    try std.testing.expectEqual(@as(u32, 0), a_children[0].dir_count);
    // a: 80-20, files 3-1, dirs 2-1
    try std.testing.expectEqual(@as(u64, 60), root_children[0].total_size);
    try std.testing.expectEqual(@as(u32, 2), root_children[0].file_count);
    try std.testing.expectEqual(@as(u32, 1), root_children[0].dir_count);
    const updated = makeEntry("root", 80, &.{});
    var refreshed = try state.refreshed(&updated);
    defer refreshed.deinit();
    try std.testing.expectEqual(@as(i128, -20), growth(&updated, &refreshed.sort_cache.baseline));
    // root: 100-20, files 4-1, dirs 3-1
    try std.testing.expectEqual(@as(u64, 80), root.total_size);
    try std.testing.expectEqual(@as(u32, 3), root.file_count);
    try std.testing.expectEqual(@as(u32, 2), root.dir_count);

    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir("a/b/c", .{}));
    var parent = try tmp.dir.openDir("a/b", .{});
    parent.close();

    var again = try state.buildList();
    defer again.deinit(allocator);
    try std.testing.expect(findItem(again.items, 2, "c") == null);
    try std.testing.expect(findItem(again.items, 1, "b") != null);
}

test "render: delete confirm shows full path and size" {
    const allocator = std.testing.allocator;
    var children = [_]types.DirEntry{
        makeEntry("a", 40, &.{}),
    };
    var root = makeEntry("demo", 40, &children);
    var state = try State.init(allocator, &root, "/demo");
    defer state.deinit();
    state.confirm_delete = true;

    var list = try state.buildList();
    defer list.deinit(allocator);
    var rendered = try renderToString(allocator, &state, list.items);
    defer rendered.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Delete /demo/a (40 B)? [y/N]") != null);
}

test "render: control characters in directory names are visible" {
    const allocator = std.testing.allocator;
    const hostile = "esc\x1b[31mRED\x1b[2Jx";
    var children = [_]types.DirEntry{
        makeEntry(hostile, 40, &.{}),
    };
    var root = makeEntry(hostile, 40, &children);
    var state = try State.init(allocator, &root, "/demo");
    defer state.deinit();

    var list = try state.buildList();
    defer list.deinit(allocator);
    var rendered = try renderToString(allocator, &state, list.items);
    defer rendered.deinit(allocator);

    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "esc?[31mRED?[2Jx") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, hostile) == null);
}

test "deleteItem: replaced intermediate symlink is not followed" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("tree/a/b");
    try tmp.dir.makePath("outside/b");
    {
        var inside = try tmp.dir.openDir("tree/a/b", .{});
        defer inside.close();
        const f = try inside.createFile("keep", .{});
        defer f.close();
        try f.writeAll("keep");
    }
    {
        var secret_dir = try tmp.dir.openDir("outside/b", .{});
        defer secret_dir.close();
        const f = try secret_dir.createFile("SECRET", .{});
        defer f.close();
        try f.writeAll("SECRET!");
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmp.dir.realpath("tree", &path_buf);
    var b_children = [_]types.DirEntry{makeEntry("b", 4, &.{})};
    var a_children = [_]types.DirEntry{makeEntry("a", 4, &b_children)};
    var root = makeEntry("tree", 4, &a_children);
    {
        var base_dir = try std.fs.openDirAbsolute(base, .{});
        defer base_dir.close();
        try stampTree(&root, base_dir);
    }

    var tree = try tmp.dir.openDir("tree", .{});
    defer tree.close();
    try posix.renameat(tree.fd, "a", tree.fd, "a.saved");
    var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside = try tmp.dir.realpath("outside", &outside_buf);
    try tree.symLink(outside, "a", .{ .is_directory = true });

    var state = try State.init(allocator, &root, base);
    defer state.deinit();
    try state.expanded.put(@intFromPtr(&a_children[0]), {});
    var list = try state.buildList();
    defer list.deinit(allocator);
    const idx = findItem(list.items, 1, "b") orelse return error.TestUnexpectedResult;

    try std.testing.expect(!try state.deleteItem(list.items, idx));

    var secret = try tmp.dir.openDir("outside/b", .{});
    defer secret.close();
    const secret_file = try secret.openFile("SECRET", .{});
    secret_file.close();
    var saved = try tmp.dir.openDir("tree/a.saved/b", .{});
    defer saved.close();
    const keep = try saved.openFile("keep", .{});
    keep.close();
}

test "deleteItem: directory replaced by another inode is not deleted" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("tree/a/b");
    try tmp.dir.makePath("tree/decoy/b");
    {
        var inside = try tmp.dir.openDir("tree/a/b", .{});
        defer inside.close();
        const f = try inside.createFile("keep", .{});
        defer f.close();
        try f.writeAll("keep");
    }
    {
        var secret_dir = try tmp.dir.openDir("tree/decoy/b", .{});
        defer secret_dir.close();
        const f = try secret_dir.createFile("SECRET", .{});
        defer f.close();
        try f.writeAll("SECRET!");
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmp.dir.realpath("tree", &path_buf);
    var b_children = [_]types.DirEntry{makeEntry("b", 4, &.{})};
    var a_children = [_]types.DirEntry{makeEntry("a", 4, &b_children)};
    var root = makeEntry("tree", 4, &a_children);
    {
        var base_dir = try std.fs.openDirAbsolute(base, .{});
        defer base_dir.close();
        try stampTree(&root, base_dir);
    }

    var tree = try tmp.dir.openDir("tree", .{});
    defer tree.close();
    try posix.renameat(tree.fd, "a", tree.fd, "a.saved");
    try posix.renameat(tree.fd, "decoy", tree.fd, "a");

    var state = try State.init(allocator, &root, base);
    defer state.deinit();
    try state.expanded.put(@intFromPtr(&a_children[0]), {});
    var list = try state.buildList();
    defer list.deinit(allocator);
    const idx = findItem(list.items, 1, "b") orelse return error.TestUnexpectedResult;

    try std.testing.expect(!try state.deleteItem(list.items, idx));

    var secret = try tmp.dir.openDir("tree/a/b", .{});
    defer secret.close();
    const secret_file = try secret.openFile("SECRET", .{});
    secret_file.close();
    var saved = try tmp.dir.openDir("tree/a.saved/b", .{});
    defer saved.close();
    const keep = try saved.openFile("keep", .{});
    keep.close();
}

test "regression #94: Ctrl-C quits even while a delete is waiting for confirmation" {
    try std.testing.expectEqual(Key.ctrl_c, decodeKey("\x03"));
    try std.testing.expectEqual(Key.quit, decodeKey("q"));
    try std.testing.expectEqual(Key.quit, decodeKey("Q"));
    try std.testing.expectEqual(Key.up, decodeKey("\x1b[A"));
    try std.testing.expectEqual(Key.down, decodeKey("\x1b[B"));
    try std.testing.expectEqual(Key.right, decodeKey("\x1b[C"));
    try std.testing.expectEqual(Key.left, decodeKey("\x1b[D"));
    try std.testing.expectEqual(Key.escape, decodeKey("\x1b"));
    try std.testing.expectEqual(Key.unknown, decodeKey(""));

    try std.testing.expect(shouldLeaveTui(.ctrl_c, false));
    try std.testing.expect(shouldLeaveTui(.ctrl_c, true));
    try std.testing.expect(shouldLeaveTui(.quit, false));
    try std.testing.expect(!shouldLeaveTui(.quit, true));
}

test "regression #94: help line tells the user Ctrl-C quits" {
    const allocator = std.testing.allocator;
    const root = makeEntry(".", 0, &.{});
    var state = try State.init(allocator, &root, ".");
    defer state.deinit();
    var rendered = try renderToString(allocator, &state, &.{});
    defer rendered.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "[q/^C] quit") != null);
}

test "regression #94: restore shows the cursor, leaves the alternate screen, and does not clear it" {
    try std.testing.expectEqualStrings("\x1b[?1049h\x1b[?25l", esc.enter_screen);
    try std.testing.expectEqualStrings("\x1b[?25h\x1b[?1049l", esc.leave_screen);
    try std.testing.expect(std.mem.indexOf(u8, esc.leave_screen, esc.clear_screen) == null);

    const saved_out = try posix.dup(STDOUT_FD);
    var restored_out = false;
    errdefer if (!restored_out) {
        _ = posix.dup2(saved_out, STDOUT_FD) catch {};
        posix.close(saved_out);
    };

    const pipe = try posix.pipe();
    defer posix.close(pipe[0]);
    try posix.dup2(pipe[1], STDOUT_FD);
    posix.close(pipe[1]);

    termios_saved.store(false, .release);
    terminal_active.store(false, .release);
    defer terminal_active.store(false, .monotonic);
    restoreTerminal();
    terminal_active.store(true, .release);
    restoreTerminal();
    restoreTerminal();

    try posix.dup2(saved_out, STDOUT_FD);
    posix.close(saved_out);
    restored_out = true;

    var buf: [64]u8 = undefined;
    const n = try posix.read(pipe[0], &buf);
    try std.testing.expectEqualStrings("\x1b[?25h\x1b[?1049l", buf[0..n]);
}

fn handlerPtr(action: posix.Sigaction) usize {
    return @intFromPtr(action.handler.handler);
}

test "regression #94: SIGTERM, SIGHUP, and SIGINT restore the terminal" {
    const signals = [_]u6{ posix.SIG.TERM, posix.SIG.HUP, posix.SIG.INT };
    var saved: [signals.len]posix.Sigaction = undefined;
    for (signals, 0..) |sig, i| {
        posix.sigaction(sig, null, &saved[i]);
    }
    defer {
        for (signals, 0..) |sig, i| {
            posix.sigaction(sig, &saved[i], null);
        }
    }

    setupShutdownHandlers();
    for (signals) |sig| {
        var got: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &got);
        try std.testing.expectEqual(@intFromPtr(&handleShutdown), handlerPtr(got));
    }
}

test "display width: ascii is 1 column and hiragana is 2" {
    try std.testing.expectEqual(@as(usize, 1), textWidth("a"));
    try std.testing.expectEqual(@as(usize, 2), textWidth("あ"));
    try std.testing.expectEqual(@as(usize, 1), textWidth("?"));
    try std.testing.expectEqual(@as(usize, 4), textWidth(PREFIX_VERT));
    try std.testing.expectEqual(@as(usize, 4), textWidth(CONNECTOR_MID));
    try std.testing.expectEqual(@as(usize, 4), textWidth(CONNECTOR_LAST));
}

test "regression #95: render stays inside the terminal and truncates long names" {
    const allocator = std.testing.allocator;
    const long_name = "n" ** 180;
    var children: [30]types.DirEntry = undefined;
    for (&children, 0..) |*child, i| {
        child.* = makeEntry(if (i == 0) long_name else "dir", 5000 - @as(u64, i), &.{});
    }
    var root = makeEntry("root", 0, &children);
    var state = try State.init(allocator, &root, "/tmp/root");
    defer state.deinit();

    var list = try state.buildList();
    defer list.deinit(allocator);
    try std.testing.expect(list.items.len > 12);

    const rows: usize = 12;
    const cols: usize = 40;
    var top = try renderFrame(allocator, &state, list.items, rows, cols);
    defer top.deinit(allocator);
    try std.testing.expect(renderedRows(top.items) <= rows);
    try std.testing.expect(linesFit(top.items, cols));
    try std.testing.expect(std.mem.indexOf(u8, top.items, long_name) == null);
    try std.testing.expect(std.mem.indexOf(u8, top.items, ellipsis) != null);
    try std.testing.expect(std.mem.indexOf(u8, top.items, " items") != null);

    state.cursor = list.items.len - 1;
    var bottom = try renderFrame(allocator, &state, list.items, rows, cols);
    defer bottom.deinit(allocator);
    try std.testing.expect(renderedRows(bottom.items) <= rows);
    try std.testing.expect(linesFit(bottom.items, cols));

    state.cursor = 0;
    state.confirm_delete = true;
    var confirming = try renderFrame(allocator, &state, list.items, rows, cols);
    defer confirming.deinit(allocator);
    try std.testing.expect(renderedRows(confirming.items) <= rows);
    try std.testing.expect(linesFit(confirming.items, cols));
    try std.testing.expect(std.mem.indexOf(u8, confirming.items, "Delete ") != null);
    try std.testing.expect(std.mem.indexOf(u8, confirming.items, "[y/N]") != null);
    try std.testing.expect(std.mem.indexOf(u8, confirming.items, long_name) == null);

    state.confirm_delete = false;
    state.setDeleteError(error.FileNotFound, long_name);
    var status = try renderFrame(allocator, &state, list.items, rows, cols);
    defer status.deinit(allocator);
    try std.testing.expect(renderedRows(status.items) <= rows);
    try std.testing.expect(linesFit(status.items, cols));
    try std.testing.expect(std.mem.indexOf(u8, status.items, "delete failed (FileNotFound):") != null);
    try std.testing.expect(std.mem.indexOf(u8, status.items, long_name) == null);

    state.confirm_delete = true;
    var both = try renderFrame(allocator, &state, list.items, rows, cols);
    defer both.deinit(allocator);
    try std.testing.expect(renderedRows(both.items) <= rows);
    try std.testing.expect(linesFit(both.items, cols));

    const wide = "あ" ** 20;
    var wide_children = [_]types.DirEntry{
        makeEntry(wide, 10, &.{}),
    };
    var wide_root = makeEntry("root", 10, &wide_children);
    var wide_state = try State.init(allocator, &wide_root, "/tmp/wide");
    defer wide_state.deinit();
    var wide_list = try wide_state.buildList();
    defer wide_list.deinit(allocator);
    // サイズ列は 9 桁。先頭の装飾のあと、全角 1 文字と省略記号を出すには 22 桁いる。
    var wide_frame = try renderFrame(allocator, &wide_state, wide_list.items, 24, 22);
    defer wide_frame.deinit(allocator);
    try std.testing.expect(renderedRows(wide_frame.items) <= 24);
    try std.testing.expect(linesFit(wide_frame.items, 22));
    try std.testing.expect(std.mem.indexOf(u8, wide_frame.items, wide) == null);
    const wide_line = lineContaining(wide_frame.items, "あ") orelse return error.TestUnexpectedResult;
    try std.testing.expect(visibleWidth(wide_line) <= 22);
}

test "regression #95: tree bars follow ancestors and the path shows drill-down" {
    const allocator = std.testing.allocator;
    var a_children = [_]types.DirEntry{
        makeEntry("a-leaf", 10, &.{}),
    };
    var b_children = [_]types.DirEntry{
        makeEntry("b-leaf", 5, &.{}),
    };
    var root_children = [_]types.DirEntry{
        makeEntry("a", 50, &a_children),
        makeEntry("b", 20, &b_children),
    };
    var root = makeEntry("demo", 70, &root_children);
    var state = try State.init(allocator, &root, "/demo");
    defer state.deinit();
    try state.expanded.put(@intFromPtr(&root_children[0]), {});
    try state.expanded.put(@intFromPtr(&root_children[1]), {});

    var list = try state.buildList();
    defer list.deinit(allocator);
    var rendered = try renderFrame(allocator, &state, list.items, 24, 80);
    defer rendered.deinit(allocator);
    try std.testing.expect(renderedRows(rendered.items) <= 24);
    try std.testing.expect(linesFit(rendered.items, 80));
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "[q/^C] quit") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Path: /demo") != null);

    const a_line = lineContaining(rendered.items, "a-leaf") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, a_line, "│") != null);
    const b_line = lineContaining(rendered.items, "b-leaf") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, b_line, "│") == null);

    try state.root_stack.append(allocator, &root_children[0]);
    var drilled = try state.buildList();
    defer drilled.deinit(allocator);
    var drilled_frame = try renderFrame(allocator, &state, drilled.items, 24, 80);
    defer drilled_frame.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, drilled_frame.items, "Path: /demo/a") != null);
    try std.testing.expect(linesFit(drilled_frame.items, 80));
}

test "regression #96: a zero-byte read is EOF and quits instead of spinning" {
    beginStdinTest();
    defer endStdinTest();

    const saved_in = try posix.dup(STDIN_FD);
    var restored_in = false;
    errdefer if (!restored_in) {
        _ = posix.dup2(saved_in, STDIN_FD) catch {};
        posix.close(saved_in);
    };

    const pipe = try posix.pipe();
    defer posix.close(pipe[0]);
    // 書き込み側を閉じると read は 0 バイト（EOF）を返す。端末切断と同じ。
    posix.close(pipe[1]);
    try posix.dup2(pipe[0], STDIN_FD);

    const key = try readKey();

    try posix.dup2(saved_in, STDIN_FD);
    posix.close(saved_in);
    restored_in = true;

    try std.testing.expectEqual(Key.quit, key);
    try std.testing.expect(shouldLeaveTui(key, false));
}

fn expectTaken(parser: *KeyParser, key: Key) !void {
    try std.testing.expectEqual(key, parser.take() orelse return error.TestUnexpectedResult);
}

test "regression #97: every byte in a read is a key, and a split ESC sequence stays intact" {
    var parser = KeyParser{};
    parser.push("jJkKq");
    try expectTaken(&parser, .down);
    try expectTaken(&parser, .down);
    try expectTaken(&parser, .up);
    try expectTaken(&parser, .up);
    try expectTaken(&parser, .quit);
    try std.testing.expect(parser.take() == null);

    // 矢印の連打が 1 回の read に載っても、先頭だけで捨てない。
    parser = .{};
    parser.push("\x1b[A\x1b[B\x1b[C\x1b[D");
    try expectTaken(&parser, .up);
    try expectTaken(&parser, .down);
    try expectTaken(&parser, .right);
    try expectTaken(&parser, .left);

    // 分割された CSI。途中ではキーにせず、続きが揃ってから矢印にする。
    parser = .{};
    parser.push("\x1b");
    try std.testing.expect(parser.take() == null);
    parser.push("[");
    try std.testing.expect(parser.take() == null);
    parser.push("1;5C");
    try expectTaken(&parser, .right);

    // application cursor mode（\x1bOA）と、その分割。
    parser = .{};
    parser.push("\x1bOA\x1bOB\x1bOC\x1bOD");
    try expectTaken(&parser, .up);
    try expectTaken(&parser, .down);
    try expectTaken(&parser, .right);
    try expectTaken(&parser, .left);
    parser = .{};
    parser.push("\x1bO");
    try std.testing.expect(parser.take() == null);
    parser.push("A");
    try expectTaken(&parser, .up);

    parser = .{};
    parser.push("\x1b[H\x1b[F\x1b[1~\x1b[4~\x1b[5~\x1b[6~\x1b[7~\x1b[8~\x1bOH\x1bOF");
    try expectTaken(&parser, .home);
    try expectTaken(&parser, .end);
    try expectTaken(&parser, .home);
    try expectTaken(&parser, .end);
    try expectTaken(&parser, .page_up);
    try expectTaken(&parser, .page_down);
    try expectTaken(&parser, .home);
    try expectTaken(&parser, .end);
    try expectTaken(&parser, .home);
    try expectTaken(&parser, .end);
    try std.testing.expect(parser.take() == null);

    // 修飾付き PageUp（5;3~）もページ移動。番号の前で切れてもつなぐ。
    parser = .{};
    parser.push("\x1b[5;");
    try std.testing.expect(parser.take() == null);
    parser.push("3~");
    try expectTaken(&parser, .page_up);

    // 続きが来ない単独 ESC はキャンセル。すでにバッファにある次の文字は別キー。
    parser = .{};
    parser.push("\x1b");
    try std.testing.expect(parser.take() == null);
    try std.testing.expectEqual(Key.escape, parser.flushIncomplete());
    parser = .{};
    parser.push("\x1bq");
    try expectTaken(&parser, .escape);
    try expectTaken(&parser, .quit);

    try std.testing.expectEqual(@as(usize, 0), cursorAfter(4, 10, .home, 3));
    try std.testing.expectEqual(@as(usize, 9), cursorAfter(4, 10, .end, 3));
    try std.testing.expectEqual(@as(usize, 1), cursorAfter(4, 10, .page_up, 3));
    try std.testing.expectEqual(@as(usize, 7), cursorAfter(4, 10, .page_down, 3));
    try std.testing.expectEqual(@as(usize, 9), cursorAfter(8, 10, .page_down, 3));
    try std.testing.expectEqual(@as(usize, 0), cursorAfter(0, 0, .end, 3));
    try std.testing.expectEqual(@as(usize, 3), cursorAfter(4, 10, .up, 0));
    try std.testing.expectEqual(@as(usize, 5), cursorAfter(4, 10, .down, 0));
}

test "regression #97: readKey returns each buffered key and finishes a split ESC sequence" {
    beginStdinTest();
    defer endStdinTest();

    const saved_in = try posix.dup(STDIN_FD);
    var restored_in = false;
    errdefer if (!restored_in) {
        _ = posix.dup2(saved_in, STDIN_FD) catch {};
        posix.close(saved_in);
    };

    const burst = try posix.pipe();
    defer posix.close(burst[0]);
    try posix.dup2(burst[0], STDIN_FD);
    // 4 バイトで切っていた頃は \x1b[A の直後の \x1b が落ち、次の read が OBj になっていた。
    const burst_bytes = "\x1b[A\x1bOBj";
    try std.testing.expectEqual(burst_bytes.len, try posix.write(burst[1], burst_bytes));
    posix.close(burst[1]);

    try std.testing.expectEqual(Key.up, try readKey());
    try std.testing.expectEqual(Key.down, try readKey());
    try std.testing.expectEqual(Key.down, try readKey());
    try std.testing.expectEqual(Key.quit, try readKey());

    const split = try posix.pipe();
    defer posix.close(split[0]);
    try posix.dup2(split[0], STDIN_FD);
    // 先に ESC だけ届いた状態。続きはパイプにあり、待たずに Home になる。
    input_parser.push("\x1b[");
    const tail = "H";
    try std.testing.expectEqual(tail.len, try posix.write(split[1], tail));
    posix.close(split[1]);
    try std.testing.expectEqual(Key.home, try readKey());
    try std.testing.expectEqual(Key.quit, try readKey());

    // 続きが来ずに閉じた単独 ESC はキャンセル。EOF を quit に潰さない。
    const lone = try posix.pipe();
    defer posix.close(lone[0]);
    try posix.dup2(lone[0], STDIN_FD);
    const esc_only = "\x1b";
    try std.testing.expectEqual(esc_only.len, try posix.write(lone[1], esc_only));
    posix.close(lone[1]);
    try std.testing.expectEqual(Key.escape, try readKey());
    try std.testing.expectEqual(Key.quit, try readKey());

    try posix.dup2(saved_in, STDIN_FD);
    posix.close(saved_in);
    restored_in = true;
}

test "rescan matches paths after reordering and keeps expanded selection" {
    var before = [_]types.DirEntry{ makeEntry("a", 9, &.{}), makeEntry("b", 1, &.{}) };
    var dirs = [_]types.DirEntry{makeEntry("project", 10, &before)};
    const root = makeEntry("root", 10, &dirs);
    var old = try State.init(std.testing.allocator, &root, "/root");
    defer old.deinit();
    try old.expanded.put(@intFromPtr(&dirs[0]), {});
    old.cursor = 1;
    old.sort_mode = .growth;
    var after = [_]types.DirEntry{ makeEntry("b", 10, &.{}), makeEntry("a", 8, &.{}), makeEntry("c", 2, &.{}) };
    var fresh = [_]types.DirEntry{makeEntry("project", 20, &after)};
    const updated = makeEntry("root", 20, &fresh);
    var next = try old.refreshed(&updated);
    defer next.deinit();
    const list = try next.visibleItems();
    try std.testing.expectEqual(@as(usize, 4), list.len);
    try std.testing.expectEqualStrings("a", list[next.cursor].entry.nameSlice());
    try std.testing.expectEqualStrings("b", list[1].entry.nameSlice());
    try std.testing.expectEqual(@as(i128, -1), growth(&after[1], &next.sort_cache.baseline));
    try std.testing.expectEqual(@as(i128, 2), growth(&after[2], &next.sort_cache.baseline));
}

test "rescan uses the most recent scan and recovers when the drilled path disappears" {
    var children = [_]types.DirEntry{makeEntry("app", 7, &.{})};
    const root = makeEntry("root", 7, &children);
    var first = try State.init(std.testing.allocator, &root, "/root");
    defer first.deinit();
    try first.root_stack.append(first.allocator, &children[0]);
    const empty = makeEntry("root", 0, &.{});
    var second = try first.refreshed(&empty);
    defer second.deinit();
    try std.testing.expectEqual(&empty, second.currentRoot());
    var third = try second.refreshed(&root);
    defer third.deinit();
    var output: std.ArrayList(u8) = .{};
    defer output.deinit(std.testing.allocator);
    try render(output.writer(std.testing.allocator), &third, try third.visibleItems(), .{ .cols = 100, .rows = 24 });
    try std.testing.expect(std.mem.indexOf(u8, output.items, "+7") != null);
}
