const Progress = @This();
const std = @import("std");
const xet = @import("xet");
const Io = std.Io;
const File = Io.File;
const posix = std.posix;
const os = @import("builtin").os.tag;
const Counter = std.atomic.Value(u64);

task: ?Io.Future(void) = null,
stats: xet.Stats = .{},
local: Counter = .init(0),
total: Counter = .init(0),
limit: Counter = .init(0),
completed: u64 = 0,
color: Color = .none,
elapsed: ?Io.Duration = null,

// A push can scan a file and then pack it. Count its size only once.
// A cache hit may finish with no scan or transfer at all.
pub fn begin(p: *Progress, size: u64) void {
    p.limit.store(p.completed +| size, .release);
}

pub fn finish(p: *Progress) void {
    p.completed = p.limit.load(.monotonic);
    p.local.store(p.completed -| p.stats.logical.load(.monotonic), .monotonic);
}

const Frame = struct {
    push: bool,
    done: u64,
    total: u64,
    payload: u64 = 0,
    reused: u64 = 0,
    requests: u64 = 0,

    // Ease only the bar. Keep it within two percentage points of the live count.
    fn advance(f: Frame, previous: u64) u64 {
        if (f.done == f.total) return f.done;
        return f.done - @min((f.done -| previous) / 2, f.total / 50);
    }

    pub fn reuseLabel(f: Frame) []const u8 {
        return if (f.push) "deduped" else "reused";
    }
};

pub fn snapshot(p: *const Progress, push: bool) Frame {
    const limit = p.limit.load(.acquire);
    const local = p.local.load(.monotonic);
    const stats = p.stats.snapshot();
    return .{
        .push = push,
        .done = @min(limit, local +| stats.logical),
        .total = p.total.load(.monotonic),
        .payload = if (push) stats.sent else stats.received,
        .reused = if (push) stats.deduplicated else stats.reused,
        .requests = stats.active_requests,
    };
}

pub fn start(p: *Progress, init: std.process.Init, push: bool) !void {
    const io = init.io;
    const env = init.environ_map;
    const term = env.get("TERM") orelse "";
    if (std.mem.eql(u8, term, "dumb")) return;
    const err = File.stderr();
    if (!try err.isTty(io)) return;
    err.enableAnsiEscapeCodes(io) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    const no_color: []const u8 = env.get("NO_COLOR") orelse "";
    p.color = if (no_color.len != 0)
        .none
    else if (env.get("COLORTERM") != null or std.mem.endsWith(u8, term, "256color"))
        .palette
    else
        .basic;
    native = p.color != .none and supportsProgress(term, env.get("TERM_PROGRAM") orelse "", env.contains("WT_SESSION"));
    p.task = io.concurrent(render, .{ p, io, push }) catch return;
}

pub fn stop(p: *Progress, io: Io) void {
    if (p.task) |*task| task.cancel(io);
}

fn columns(io: Io) Io.Cancelable!usize {
    if (os == .windows) {
        var info = std.os.windows.CONSOLE.USER_IO.GET_SCREEN_BUFFER_INFO;
        if (try info.operate(io, .stderr()) != .SUCCESS) return 0;
        return @intCast(@max(0, info.Data.dwWindowSize.X));
    }
    var size: posix.winsize = std.mem.zeroes(posix.winsize);
    const rc = (try io.operate(.{ .device_io_control = .{
        .file = .stderr(),
        .code = posix.T.IOCGWINSZ,
        .arg = &size,
    } })).device_io_control;
    return if (rc < 0) 0 else size.col;
}

// OSC 9 can also mean a desktop notification. Only send it to known terminals.
fn supportsProgress(term: []const u8, program: []const u8, windows_terminal: bool) bool {
    if (std.mem.startsWith(u8, term, "screen") or std.mem.startsWith(u8, term, "tmux")) return false;
    return std.mem.eql(u8, term, "xterm-ghostty") or std.mem.eql(u8, term, "xterm-kitty") or
        std.mem.eql(u8, program, "ghostty") or std.mem.eql(u8, program, "WezTerm") or windows_terminal;
}

// Set once before the renderer starts, including its signal handlers.
var native = false;
const remove_progress = "\x1b]9;4;0\x1b\\";

fn percentage(done: u64, total: u64) ?u8 {
    // Pulse during discovery and while final writes are still pending.
    if (done >= total) return null;
    return @intCast(@as(u128, done) * 100 / total);
}

const Report = struct {
    last: ?u8 = null,
    refresh_ms: u64 = 0,

    fn update(r: *Report, w: *Io.Writer, percent: ?u8, ms: u64) !void {
        // Ghostty expires stale progress. Refresh even when the value stalls.
        if (percent == r.last and ms < r.refresh_ms) return;
        if (percent) |n|
            try w.print("\x1b]9;4;1;{d}\x1b\\", .{n})
        else
            try w.writeAll("\x1b]9;4;3\x1b\\");
        r.last = percent;
        r.refresh_ms = ms + 950;
    }
};

// Park at the start of the logical line. A narrower terminal can reflow
// the previous frame onto several rows below this one.
const erase = "\r\x1b[J";
// A resize can race the width query. Clip that frame instead of wrapping it.
const nowrap = "\x1b[?7l";
const wrap = "\x1b[?7h";
const hide = if (os == .windows) "" else "\x1b[?25l";
const show = if (os == .windows) "" else "\x1b[?25h";
var visible = false; // Protected by the stderr lock.

// Restore the cursor even when the shell interrupts us. Use only a raw
// write in the signal handler, then let the default disposition take over.
fn interrupt(sig: posix.SIG) callconv(.c) void {
    const cleanup = wrap ++ erase ++ show;
    const bytes: []const u8 = if (native) cleanup ++ remove_progress else cleanup;
    _ = posix.system.write(posix.STDERR_FILENO, bytes.ptr, bytes.len);
    posix.raise(sig) catch {};
}

fn interrupts(enable: bool) void {
    if (os == .windows) return;
    for ([_]posix.SIG{ .INT, .TERM, .HUP, .QUIT }) |sig| {
        var action: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &action);
        if (action.handler.handler != (if (enable) posix.SIG.DFL else &interrupt)) continue;
        action.handler.handler = if (enable) &interrupt else posix.SIG.DFL;
        action.flags = if (enable) posix.SA.RESETHAND else 0;
        posix.sigaction(sig, &action, null);
    }
}

fn clearLine(w: *Io.Writer) void {
    if (visible) w.writeAll(erase ++ show) catch {};
    visible = false;
}

fn lock(buffer: []u8) Io.Terminal {
    const term = std.debug.lockStderr(buffer).terminal();
    clearLine(term.writer);
    return term;
}

pub fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const term = lock(&buf);
    defer std.debug.unlockStderr();
    std.log.defaultLogFileTerminal(level, scope, fmt, args, term) catch {};
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const term = lock(&buf);
    defer std.debug.unlockStderr();
    term.writer.print(fmt, args) catch {};
}

fn render(p: *Progress, io: Io, push: bool) void {
    const start_time = Io.Timestamp.now(io, .awake);
    io.sleep(.fromMilliseconds(180), .awake) catch return;
    interrupts(true);
    defer interrupts(false);
    defer {
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        if (p.elapsed != null) p.elapsed = .fromMilliseconds(start_time.untilNow(io, .awake).toMilliseconds());
        print("{s}", .{if (native) remove_progress else ""});
    }
    var report: Report = .{};
    // A failed size query or zero columns means the width is unknown.
    var width: usize = 60;
    var tick: usize = 0;
    var fill: u64 = 0;
    while (true) : (tick +%= 1) {
        const cols = columns(io) catch return;
        if (cols != 0) width = cols;
        const frame = p.snapshot(push);
        fill = frame.advance(fill);
        const ms: u64 = @intCast(@max(1, start_time.untilNow(io, .awake).toMilliseconds()));
        {
            var buf: [1024]u8 = undefined;
            const w = std.debug.lockStderr(&buf).terminal().writer;
            defer std.debug.unlockStderr();
            if (native) report.update(w, percentage(frame.done, frame.total), ms) catch return;
            if (width < 8) {
                clearLine(w);
            } else {
                if (!visible) w.writeAll(hide) catch return;
                visible = true;
                w.writeAll(erase ++ nowrap) catch return;
                draw(w, width, p.color, tick, frame, fill, frame.done *| 1000 / ms) catch return;
                w.writeAll("\r" ++ wrap) catch return;
                p.elapsed = .zero;
            }
        }
        io.sleep(.fromMilliseconds(65), .awake) catch return;
    }
}

const Color = enum { none, basic, palette };
const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
const sea = [_]u8{ 26, 32, 38, 44, 80, 122 };
const dusk = [_]u8{ 62, 99, 135, 171, 212, 218 };

fn rail(w: *Io.Writer, n: usize, push: bool, color: Color, tick: usize, done: u64, total: u64) !void {
    const palette = if (push) dusk else sea;
    const steps: usize = if (total == 0) 0 else @intCast(@as(u128, done) * (2 * n) / total);
    const cycle = 2 * (n - 1);
    const head = @min(tick % cycle, cycle - tick % cycle);
    var last: ?usize = null;
    for (0..n) |i| {
        const distance = @max(i, head) - @min(i, head);
        const on = if (total == 0) distance <= 2 else 2 * i < steps;
        const shade = if (!on) palette.len else if (total == 0)
            palette.len - 1 - distance * 2
        else
            (i + 1) * (palette.len - 1) / @max(1, (steps + 1) / 2);
        if (last != shade) {
            switch (color) {
                .none => {},
                .basic => try w.writeAll(if (!on) "\x1b[0;2m" else if (push) "\x1b[0;35m" else "\x1b[0;36m"),
                .palette => try w.print("\x1b[38;5;{d}m", .{if (on) palette[shade] else @as(u8, 240)}),
            }
            last = shade;
        }
        try w.writeAll(if (!on) "─" else if (steps == i * 2 + 1) "╸" else "━");
    }
}

// Leave at least five cells for the bar and two for its leading space.
const min_bar = 7;

fn reserve(room: *usize, cells: usize, minimum: usize) bool {
    if (room.* < minimum + cells) return false;
    room.* -= cells;
    return true;
}

fn draw(w: *Io.Writer, width: usize, color: Color, tick: usize, frame: Frame, fill: u64, rate: u64) !void {
    std.debug.assert(width >= 8);
    const push = frame.push;
    const done = frame.done;
    const total = frame.total;
    const accent = switch (color) {
        .none => "",
        .basic => if (push) "\x1b[1;35m" else "\x1b[1;36m",
        .palette => if (push) "\x1b[1;38;5;212m" else "\x1b[1;38;5;80m",
    };
    const reset = if (color == .none) "" else "\x1b[0m";
    const dim = if (color == .none) "" else "\x1b[2m";
    try w.print(" {s}{s} {s}{s}", .{ accent, spinner[tick % spinner.len], if (push) "push" else "pull", reset });
    if (width < 14) return;

    const percent = percentage(done, total);
    const active = percent != null;
    var buf: [19]u8 = undefined;
    const status = if (percent) |n|
        try std.fmt.bufPrint(&buf, "{d:3}%", .{n})
    else if (total == 0)
        if (width < 26) "scan" else "scanning"
    else if (width < 26) "sync" else "finishing";

    // Seven cells for the label, two before the status and one to avoid wrapping.
    var room = width - 10 - status.len;
    const bytes = reserve(&room, if (active) 21 else 11, min_bar);
    const speed = bytes and reserve(&room, 13, min_bar);
    const sec = if (active and rate != 0) @divCeil(total - done, rate) else 0;
    const eta = speed and sec != 0 and sec < 360000 and reserve(&room, 11, min_bar);

    // Keep at least twelve cells of bar when adding Xet details.
    const min_detail = 14;
    const details = total != 0 or frame.payload != 0 or frame.requests != 0 or frame.reused != 0;
    const payload = details and reserve(&room, 13, min_detail);
    const reused = payload and frame.reused != 0 and reserve(&room, 12 + frame.reuseLabel().len, min_detail);
    const requests = payload and reserve(&room, std.fmt.count("  {d:2} req", .{frame.requests}), min_detail);

    if (room >= min_bar) {
        try w.writeAll("  ");
        try rail(w, room - 2, push, color, tick, fill, total);
        try w.writeAll(reset);
    } else try w.splatByteAll(' ', room);

    try w.print("  {s}{s}{s}", .{ if (active) accent else dim, status, reset });
    if (bytes) {
        if (active) {
            const pair = try std.fmt.bufPrint(&buf, "{Bi:.1}/{Bi:.1}", .{ done, total });
            try w.print("  {s:>19}", .{pair});
        } else try w.print("  {Bi:>9.1}", .{done});
    }
    if (speed) try w.print("  {s}{Bi:>9.1}/s{s}", .{ accent, rate, reset });
    if (payload) {
        const transfer = try std.fmt.bufPrint(&buf, "{s} {Bi:.1}", .{ if (push) "↑" else "↓", frame.payload });
        // The arrow takes three UTF-8 bytes and one cell.
        try w.print("  {s:>13}", .{transfer});
    }
    if (reused) try w.print("  {Bi:>9.1} {s}{s}{s}", .{ frame.reused, dim, frame.reuseLabel(), reset });
    if (requests) try w.print("  {s}{d:2} req{s}", .{ dim, frame.requests, reset });
    if (!eta) return;
    if (sec < 6000) {
        try w.print("  {s}ETA {d:0>2}:{d:0>2}{s}", .{ dim, sec / 60, sec % 60, reset });
    } else {
        try w.print("  {s}ETA {d:0>2}h{d:0>2}{s}", .{ dim, sec / 3600, sec / 60 % 60, reset });
    }
}

test "progress counts completed work once across scan and transfer" {
    var p: Progress = .{};
    p.begin(6);
    _ = p.local.fetchAdd(6, .monotonic);
    p.finish();
    try std.testing.expectEqual(6, p.snapshot(true).done);
    p.begin(8);
    _ = p.local.fetchAdd(8, .monotonic);
    _ = p.stats.logical.fetchAdd(8, .monotonic);
    try std.testing.expectEqual(14, p.snapshot(true).done);
    p.finish();
    p.begin(7);
    try std.testing.expectEqual(14, p.snapshot(true).done);
    p.finish(); // Entirely reused.
    try std.testing.expectEqual(21, p.snapshot(true).done);
}

test "frames fill the available width without wrapping" {
    var buf: [2048]u8 = undefined;
    const max = std.math.maxInt(u64);
    for (8..513) |width| {
        for ([_][2]u64{ .{ 0, 0 }, .{ 7, 0 }, .{ 1, 1 }, .{ 7, 10 }, .{ 1048575, 1073741823 }, .{ max - 1, max } }) |pair| {
            var line = Io.Writer.fixed(&buf);
            var frame: Frame = .{
                .push = false,
                .done = pair[0],
                .total = pair[1],
                .payload = 1048575,
                .reused = 1048575,
                .requests = max,
            };
            try draw(&line, width, .none, width, frame, frame.done, 1048575);
            const text = line.buffered();
            try std.testing.expectEqual(if (width < 14) 7 else width - 1, try std.unicode.utf8CountCodepoints(text));
            try std.testing.expect(text[0] == ' ');
            try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
            try std.testing.expect(std.mem.find(u8, text, "100%") == null);
            if (width >= 26 and pair[1] == 1 and pair[0] == 1)
                try std.testing.expect(std.mem.find(u8, text, "finishing") != null);
            line.end = 0;
            frame.push = true;
            frame.requests = 16;
            try draw(&line, width, .palette, width, frame, frame.done, max);
        }
    }
}

test "scanning shows throughput without inventing a total" {
    var buf: [512]u8 = undefined;
    var line = Io.Writer.fixed(&buf);
    const scan: Frame = .{ .push = true, .done = 32 << 20, .total = 0 };
    try draw(&line, 113, .none, 3, scan, scan.done, 8 << 20);
    const text = line.buffered();
    try std.testing.expect(std.mem.find(u8, text, "scanning") != null);
    try std.testing.expect(std.mem.find(u8, text, "32.0MiB") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "8.0MiB/s"));
    try std.testing.expect(std.mem.findScalar(u8, text, '%') == null);
    try std.testing.expect(std.mem.find(u8, text, "ETA") == null);
}

test "live counters follow the direction even while the bar catches up" {
    var p: Progress = .{};
    p.begin(128 << 20);
    p.total.store(128 << 20, .monotonic);
    p.stats.logical.store(64 << 20, .monotonic);
    p.stats.sent.store(48 << 20, .monotonic);
    p.stats.received.store(24 << 20, .monotonic);
    p.stats.deduplicated.store(16 << 20, .monotonic);
    p.stats.reused.store(40 << 20, .monotonic);
    p.stats.active_requests.store(3, .monotonic);
    var buf: [512]u8 = undefined;
    for ([_]bool{ true, false }) |push| {
        var line = Io.Writer.fixed(&buf);
        const frame = p.snapshot(push);
        const fill = frame.advance(32 << 20);
        try std.testing.expectEqual(48, percentage(fill, frame.total).?);
        try draw(&line, 113, .none, 0, frame, fill, 8 << 20);
        const text = line.buffered();
        try std.testing.expectEqual(112, try std.unicode.utf8CountCodepoints(text));
        try std.testing.expect(std.mem.find(u8, text, "50%") != null);
        try std.testing.expect(std.mem.find(u8, text, "64.0MiB/128.0MiB") != null);
        try std.testing.expect(std.mem.find(u8, text, if (push) "↑ 48.0MiB" else "↓ 24.0MiB") != null);
        try std.testing.expect(std.mem.find(u8, text, if (push) "16.0MiB deduped" else "40.0MiB reused") != null);
        try std.testing.expect(std.mem.endsWith(u8, text, "3 req  ETA 00:08"));
    }
}

test "ETA yields to throughput in narrow terminals" {
    var buf: [512]u8 = undefined;
    var line = Io.Writer.fixed(&buf);
    for ([_]usize{ 48, 64, 80, 113 }) |width| {
        line.end = 0;
        const frame: Frame = .{ .push = true, .done = 33, .total = 100, .payload = 12 };
        try draw(&line, width, .none, 3, frame, frame.done, 10);
        try std.testing.expectEqual(width == 113, std.mem.find(u8, line.buffered(), "↑") != null);
        try std.testing.expectEqual(width >= 80, std.mem.find(u8, line.buffered(), "ETA 00:07") != null);
    }
}

test "native progress follows the transfer and refreshes stalled reports" {
    var buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var report: Report = .{};
    try report.update(&w, percentage(42, 0), 180);
    try report.update(&w, percentage(1, 3), 245);
    try report.update(&w, percentage(1, 3), 310);
    try report.update(&w, percentage(1, 3), 1245);
    try report.update(&w, percentage(3, 3), 1310);
    try std.testing.expectEqualStrings("\x1b]9;4;3\x1b\\\x1b]9;4;1;33\x1b\\" ++
        "\x1b]9;4;1;33\x1b\\\x1b]9;4;3\x1b\\", w.buffered());
}

test "avoid sending OSC 9 notifications to unknown terminals" {
    try std.testing.expect(supportsProgress("xterm-ghostty", "", false));
    try std.testing.expect(supportsProgress("xterm-256color", "ghostty", false));
    try std.testing.expect(!supportsProgress("xterm-256color", "iTerm.app", false));
    try std.testing.expect(!supportsProgress("screen-256color", "ghostty", false));
}
