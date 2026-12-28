const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Str = []const u8;
const Hub = @import("Hub.zig");
const Index = @import("Index.zig");
const Progress = @import("Progress.zig");
const Sync = @import("Sync.zig");
const Paths = @import("Paths.zig");
const Parent = @import("Parent.zig");
const push = @import("push.zig");
const pull = @import("pull.zig");

// Skip the 256 KiB per-thread signal stack when the crash handler is off.
pub const std_options: std.Options = .{
    .signal_stack_size = if (std.debug.default_enable_segfault_handler) (std.Options{}).signal_stack_size else null,
    .logFn = Progress.log,
};

const usage =
    \\Usage
    \\  buckets [OPTIONS] push BUCKET [PATH...]  Upload local files
    \\  buckets [OPTIONS] pull BUCKET [PATH...]  Download bucket files
    \\
    \\Options
    \\  -j N        Limit concurrent Xet requests
    \\  --checksum  Compare contents even when size and time match
    \\  --dry-run   Show changes without writing
    \\  --no-cache  Ignore the file index and Xet caches
    \\  -h, --help  Print this help
    \\
    \\BUCKET is NAME on your account or hf://OWNER/NAME.
    \\With no paths, sync ./NAME with the bucket root.
    \\Paths are relative to the current directory. Use . or DIR/. first to
    \\set the local root. With no further paths, sync the whole directory.
    \\On push, absolute and ../ sources use their basename. .. selects the parent.
    \\Use -- before paths starting with -.
    \\
    \\  buckets push models backup             Keep backup/ in the bucket
    \\  buckets push models backup/.           Upload the contents of backup/
    \\  buckets pull models backup/. weights   Download weights into backup/
    \\
    \\Push creates missing buckets privately. Sync keeps destination-only files.
    \\Set HF_TOKEN or use hf auth login. Public pulls accept an explicit
    \\hf://OWNER/NAME or hf://buckets/OWNER/NAME without a token.
    \\
;

const Options = struct {
    push: bool = false,
    name: Str = "",
    owner: ?Str = null,
    paths: Paths = .{},
    dry: bool = false,
    cache: bool = true,
    checksum: bool = false,
    jobs: ?usize = null,

    fn parseBucket(o: *Options, arg: Str) !void {
        if (mem.cutPrefix(u8, arg, "hf://")) |uri| {
            const path = mem.cutPrefix(u8, uri, "buckets/") orelse uri;
            const id = mem.trimEnd(u8, path, "/");
            const owner, const name = mem.cutScalar(u8, id, '/') orelse return error.InvalidBucket;
            if (!Hub.validName(owner)) return error.InvalidBucket;
            o.owner = owner;
            o.name = name;
        } else o.name = arg;
        if (!Hub.validName(o.name)) return error.InvalidBucket;
    }

    fn isHelp(arg: Str) bool {
        return mem.eql(u8, arg, "--help") or mem.eql(u8, arg, "-h");
    }

    fn parse(io: Io, arena: mem.Allocator, args: []const Str) !Options {
        if (args.len == 0) return error.Help;
        var opts: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (mem.eql(u8, arg, "pull")) break;
            if (mem.eql(u8, arg, "push")) {
                opts.push = true;
                break;
            }
            if (isHelp(arg)) return error.Help;
            if (mem.eql(u8, arg, "-j")) {
                i += 1;
                if (i == args.len) return error.Usage;
                opts.jobs = std.fmt.parseInt(usize, args[i], 10) catch return error.Usage;
                if (opts.jobs == 0) return error.Usage;
            } else if (mem.eql(u8, arg, "--no-cache")) {
                opts.cache = false;
            } else if (mem.eql(u8, arg, "--checksum")) {
                opts.checksum = true;
            } else if (mem.eql(u8, arg, "--dry-run")) {
                opts.dry = true;
            } else return error.Usage;
        } else return error.Usage;

        var literal = false;
        for (args[i + 1 ..]) |arg| {
            if (!literal and arg.len > 1 and arg[0] == '-') {
                if (isHelp(arg)) return error.Help;
                if (!mem.eql(u8, arg, "--")) return error.Usage;
                literal = true;
            } else if (opts.name.len == 0) {
                try opts.parseBucket(arg);
            } else try opts.paths.add(io, arena, arg, opts.push);
        }
        if (opts.name.len == 0) return error.Usage;
        // Push checks every explicit source before dropping redundant descendants.
        if (!opts.push) try opts.paths.prune();
        return opts;
    }
};

fn tokenPath(init: std.process.Init) !?Str {
    const env = init.environ_map;
    const arena = init.arena.allocator();
    const join = Io.Dir.path.join;
    if (env.get("HF_TOKEN_PATH")) |path| return path;
    if (env.get("HF_HOME")) |home| return try join(arena, &.{ home, "token" });
    if (env.get("XDG_CACHE_HOME")) |cache|
        return try join(arena, &.{ cache, "huggingface", "token" });
    const home = env.get("HOME") orelse return null;
    return try join(arena, &.{ home, ".cache", "huggingface", "token" });
}

fn token(init: std.process.Init) !?Str {
    const arena = init.arena.allocator();
    const raw = init.environ_map.get("HF_TOKEN") orelse blk: {
        const path = try tokenPath(init) orelse return null;
        const cwd = Io.Dir.cwd();
        const limit: Io.Limit = .limited(16 << 10);
        break :blk cwd.readFileAlloc(init.io, path, arena, limit) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
    };
    const value = mem.trim(u8, raw, " \r\n\t");
    if (value.len == 0) return null;
    if (mem.findAny(u8, value, "\r\n") != null) return error.InvalidToken;
    return try std.fmt.allocPrint(arena, "Bearer {s}", .{value});
}

fn openIndex(init: std.process.Init, root: ?Io.Dir, opts: *const Options) !Index {
    if (!opts.cache or opts.dry) return .{};
    const dir = root orelse return .{};
    const home = init.environ_map.get("HOME") orelse return .{};
    return Index.open(init.io, init.arena.allocator(), home, dir) catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        std.log.warn("cache unavailable ({s})", .{@errorName(err)});
        return .{};
    };
}

fn listBucket(hub: *Hub, arena: mem.Allocator, id: Str, opts: *Options) !Hub.Tree {
    const filter = if (!opts.push and opts.paths.items.count() != 0) &opts.paths else null;
    return hub.list(arena, filter) catch |err| {
        if (!opts.push or err != error.BucketNotFound) return err;
        if (opts.dry)
            std.debug.print("would create private bucket {s}\n", .{id})
        else
            hub.startCreate(id);
        return .empty;
    };
}

fn run(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    var opts = Options.parse(io, arena, args) catch |err| switch (err) {
        error.Help => return Io.File.stdout().writeStreamingAll(io, usage),
        else => return err,
    };
    const partial = opts.paths.items.count() != 0;
    const local = opts.paths.resolve(opts.name);

    const endpoint = init.environ_map.get("HF_ENDPOINT") orelse "https://huggingface.co";
    const origin = mem.trimEnd(u8, endpoint, "/");
    if (!Hub.trusted(origin)) return error.InvalidEndpoint;
    var progress: Progress = .{};
    if (!opts.dry) try progress.start(init, opts.push);
    errdefer progress.stop(io);
    var hub: Hub = .{
        .http = .{ .allocator = std.heap.smp_allocator, .io = io },
        .origin = origin,
        .bearer = try token(init),
    };
    defer hub.http.deinit();
    errdefer hub.waitCreated() catch {};
    if (opts.push and hub.bearer == null) return error.TokenRequired;

    const mode: Parent.OpenMode = if (opts.push and !partial) .iterate else .access;
    var root: ?Io.Dir = Parent.openRoot(io, .cwd(), local, mode) catch |err|
        if (!opts.push and err == error.FileNotFound) null else return err;
    defer if (root) |dir| dir.close(io);
    const sources = if (opts.push) try push.sources(io, arena, root.?, &opts.paths) else &.{};
    const id = try hub.select(arena, opts.owner, opts.name);
    const tree = try listBucket(&hub, arena, id, &opts);
    if (root == null and !opts.dry) root = try Parent.openRoot(io, .cwd(), local, .create);

    var index = try openIndex(init, root, &opts);
    defer if (index.dir) |dir| dir.close(io);
    var sync: Sync = .{
        .progress = if (progress.task != null) &progress else null,
        .io = io,
        .arena = arena,
        .hub = &hub,
        .tree = tree,
        .budget = .{ .requests = opts.jobs orelse 16 },
        .batch_jobs = opts.jobs,
        .buffer = &(try arena.alignedAlloc(Sync.Buffer, .fromByteUnits(std.atomic.cache_line), 1))[0],
        .index = &index,
        .load_index = !opts.checksum and index.dir != null,
        .save_index = !partial and index.dir != null,
        .dry = opts.dry,
        .cache = opts.cache,
        .checksum = opts.checksum,
    };
    defer sync.scan.deinit();
    if (opts.push) try push.run(&sync, root.?, sources) else try pull.run(&sync, root);
    if (sync.save_index) index.save(io) catch |err|
        std.log.warn("cannot save cache ({s})", .{@errorName(err)});

    progress.stop(io);
    const prefix = if (opts.dry) "dry run  " else "";
    const action = if (opts.push) "push" else "pull";
    if (progress.elapsed) |elapsed| {
        const mark = if (progress.color == .none) "✓" else "\x1b[1;32m✓\x1b[0m";
        const frame = progress.snapshot(opts.push);
        const direction = if (opts.push) "sent" else "received";
        var buf: [32]u8 = undefined;
        const reuse = if (frame.reused == 0) "" else try std.fmt.bufPrint(&buf, " · {Bi:.1} {s}", .{
            frame.reused, frame.reuseLabel(),
        });
        std.debug.print(" {s} {s} {s}  {d} changed, {d} unchanged  {Bi:.1}{s} · {Bi:.1} {s} in {f}\n", .{
            mark, action, id, sync.changed, sync.same, sync.bytes, reuse, frame.payload, direction, elapsed,
        });
        return;
    }
    std.debug.print("{s}{s} {s}  {d} changed, {d} unchanged, {d} bytes changed\n", .{
        prefix, action, id, sync.changed, sync.same, sync.bytes,
    });
}

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        const message: ?Str = switch (err) {
            error.Usage => usage,
            error.TokenRequired => "Set HF_TOKEN or use hf auth login. " ++
                "Use hf://owner/name for an anonymous pull.\n",
            error.UnsupportedSource => "Push sources must be regular files or directories.\n",
            error.Unauthorized, error.Forbidden => "Access denied. " ++
                "Check the bucket name and token permissions.\n",
            error.BucketNotFound => "Bucket not found. Check the owner and bucket name.\n",
            else => null,
        };
        if (message) |text| {
            std.debug.print("{s}", .{text});
        } else std.debug.print("buckets failed ({s})\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

test {
    _ = @import("parse.zig");
    _ = @import("Index.zig");
    _ = @import("pull.zig");
}

test "bucket first and explicit root" {
    const a = std.testing.allocator;
    const opt = try Options.parse(std.testing.io, a, &.{ "pull", "toto" });
    try std.testing.expectEqualStrings("toto", opt.paths.resolve(opt.name));
    try std.testing.expect(opt.owner == null and !opt.push and !opt.checksum);
    for ([_]Str{ "hf://alice/toto", "hf://buckets/alice/toto/" }) |uri| {
        const args = &.{ "--no-cache", "--checksum", "push", uri, "./out/." };
        const p = try Options.parse(std.testing.io, a, args);
        try std.testing.expectEqualStrings("alice", p.owner.?);
        try std.testing.expectEqualStrings("toto", p.name);
        try std.testing.expectEqualStrings("out", p.paths.resolve(p.name));
        try std.testing.expect(p.push and !p.cache and p.checksum);
    }
    const bad: []const Str = &.{ "pull", "hf://alice/../bad" };
    try std.testing.expectError(error.InvalidBucket, Options.parse(std.testing.io, a, bad));
    try std.testing.expectError(error.Usage, Options.parse(std.testing.io, a, &.{ "pull", "--bad" }));
    const old = &.{ "push", "toto", "hf://alice/out" };
    try std.testing.expectError(error.InvalidPath, Options.parse(std.testing.io, a, old));
}

test "push and pull accept a positive request limit and respect --" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var opt = try Options.parse(io, a, &.{ "-j", "1", "pull", "toto", "--", "-j" });
    try std.testing.expectEqual(1, opt.jobs.?);
    try std.testing.expect(opt.paths.matches("-j"));
    for ([_]Str{ "0", "-1", "foo", "18446744073709551616" }) |n|
        try std.testing.expectError(error.Usage, Options.parse(io, a, &.{ "-j", n, "pull", "toto" }));
    try std.testing.expectError(error.Usage, Options.parse(io, a, &.{"-j"}));
    const push_opts = try Options.parse(io, a, &.{ "-j", "4", "push", "toto" });
    try std.testing.expectEqual(4, push_opts.jobs.?);
    try std.testing.expectError(error.Usage, Options.parse(io, a, &.{ "-j", "--help" }));
}

test "global options end at the command and -- starts literal paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]Str{ "push", "pull" }) |cmd| {
        const opts = try Options.parse(io, a, &.{ "--dry-run", cmd, "models", "backup/.", "--", "--help" });
        try std.testing.expect(opts.dry and opts.paths.items.contains("--help"));
        try std.testing.expectError(error.Help, Options.parse(io, a, &.{ cmd, "--help" }));
        try std.testing.expectError(error.Usage, Options.parse(io, a, &.{ cmd, "-j", "4", "models" }));
        try std.testing.expectError(error.Usage, Options.parse(io, a, &.{ cmd, "models", "--dry-run" }));
    }
}

test "push and pull select paths relative to one leading root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]Str{ "push", "pull" }) |cmd| {
        const dir = try Options.parse(io, a, &.{ cmd, "toto", "out" });
        try std.testing.expectEqualStrings(".", dir.paths.resolve(dir.name));
        try std.testing.expect(dir.paths.items.contains("out"));
        const root = try Options.parse(io, a, &.{ cmd, "toto", "out/." });
        try std.testing.expectEqualStrings("out", root.paths.resolve(root.name));
        try std.testing.expectEqual(0, root.paths.items.count());

        const p = try Options.parse(io, a, &.{ cmd, "toto", "out/.", "dir/file" });
        try std.testing.expectEqualStrings("out", p.paths.resolve(p.name));
        try std.testing.expectEqualStrings("dir/file", p.paths.items.get("dir/file").?.local);
        try std.testing.expectError(error.Usage, Options.parse(io, a, &.{ cmd, "toto", "out/.", "other/." }));
        try std.testing.expectError(error.Usage, Options.parse(io, a, &.{ cmd, "toto", "file", "out/." }));
        try std.testing.expectError(error.InvalidPath, Options.parse(io, a, &.{ cmd, "toto", "out/.", "../file" }));
    }
}

test "path selection uses complete components" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const args = &.{ "pull", "toto", "dir/file", "file", "./dir/", "file", "--", "-x" };
    var p = try Options.parse(std.testing.io, arena.allocator(), args);
    try std.testing.expectEqualStrings(".", p.paths.resolve(p.name));
    try std.testing.expectEqual(3, p.paths.items.count());
    try std.testing.expect(!p.paths.matches("dirs/file"));
    try std.testing.expect(!p.paths.matches("file.ext"));
    try std.testing.expect(p.paths.matches("dir/sub/file"));
    try std.testing.expect(p.paths.matches("file"));
    try std.testing.expect(p.paths.matches("-x"));
    try p.paths.checkMatches();
}

test "absolute push sources use their basename" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "abc" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const file = try Io.Dir.path.join(a, &.{ dir, "file" });

    const opts = try Options.parse(io, a, &.{ "push", "toto", file });
    const list = try push.sources(io, a, .cwd(), &opts.paths);
    try std.testing.expectEqualStrings(file, list[0].path);
    try std.testing.expectEqualStrings("file", list[0].path[list[0].strip..]);
    try std.testing.expectEqual(3, list[0].stat.size);
    try std.testing.expectError(error.PathConflict, Options.parse(io, a, &.{ "push", "toto", "file", file }));
    try std.testing.expectError(error.InvalidPath, Options.parse(io, a, &.{ "pull", "toto", file }));
}
