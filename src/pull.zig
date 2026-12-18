const std = @import("std");
const Io = std.Io;
const xet = @import("xet");
const Hub = @import("Hub.zig");
const Parent = @import("Parent.zig");
const Sync = @import("Sync.zig");
const Index = @import("Index.zig");
const Str = []const u8;
const Hash = xet.Hash;
const gpa = std.heap.smp_allocator;
const Output = xet.Client.Output;

const reuse_min = 256 << 10;

const Local = struct {
    key: Hash,
    id: ?Hash = null,
};

const Want = struct {
    path: Str,
    file: *const Hub.File,
    local: ?Local,

    fn base(want: Want) ?Hash {
        const local = want.local orelse return null;
        return if (want.file.size >= reuse_min) local.id else null;
    }
};

const Action = union(enum) {
    skip,
    touch: Hash,
    download: ?Local,
};

fn touch(s: *Sync, parent: Parent, path: Str, remote: *const Hub.File, key: Hash) !void {
    const file = try parent.openFile(s.io, path);
    defer file.close(s.io);
    if (!xet.hash.eql(key, Index.key(path, try file.stat(s.io)))) return error.DestinationChanged;
    try file.setTimestamps(s.io, .{ .modify_timestamp = .{ .new = remote.mtime.? } });
    if (s.save_index) try s.remember(Index.key(path, try file.stat(s.io)), remote.id);
}

const batch_limit = 96;

// Files with a local base may need two open files during the transfer.
fn nextBatch(todo: []const Want) []const Want {
    const batch = todo[0..@min(batch_limit, todo.len)];
    const half = @min(batch.len, batch_limit / 2);
    for (batch, 0..) |want, i| {
        if (want.base() != null) return batch[0..@max(i, half)];
    }
    return batch;
}

fn sizeOf(items: []const Want) u64 {
    var n: u64 = 0;
    for (items) |want| n +|= want.file.size;
    return n;
}

pub fn run(s: *Sync, root: ?Io.Dir) !void {
    const dir = root orelse {
        // Dry run into a directory that does not exist yet.
        for (s.tree.keys(), s.tree.values()) |path, remote| s.change(path, remote.size);
        return;
    };
    var d = Download{ .sync = s, .root = dir };
    defer d.deinit();
    try d.plan();
    var todo: []const Want = d.todo.items;
    if (todo.len == 0) return;
    if (s.progress) |p| p.total.store(p.completed +| sizeOf(todo), .monotonic);
    const targets = try s.arena.alloc(Target, @min(todo.len, batch_limit));
    while (todo.len != 0) {
        const batch = nextBatch(todo);
        todo = todo[batch.len..];
        if (s.progress) |p| p.begin(sizeOf(batch));
        try d.restore(batch, targets[0..batch.len], todo.len != 0);
        if (s.progress) |p| p.finish();
    }
}

const Download = struct {
    sync: *Sync,
    root: Io.Dir,
    todo: std.ArrayList(Want) = .empty,
    known: xet.hash.Map(Str) = .empty,
    cache: ?xet.Cache = null,
    client: ?xet.Client = null,

    fn deinit(d: *Download) void {
        if (d.client) |*client| client.deinit();
        if (d.cache) |*cache| cache.deinit();
        d.known.deinit(gpa);
        d.todo.deinit(gpa);
    }

    fn plan(d: *Download) !void {
        const s = d.sync;
        var parent = Parent{ .dir = d.root };
        defer parent.close(s.io);
        for (s.tree.keys(), s.tree.values()) |path, *remote| {
            errdefer std.log.err("cannot pull {f}", .{std.zig.fmtString(path)});
            const action = try d.inspect(&parent, path, remote);
            if (action == .skip) s.same += 1 else s.change(path, remote.size);
            if (s.dry) continue;
            switch (action) {
                .skip => {},
                .touch => |key| try touch(s, parent, path, remote, key),
                .download => |local| {
                    try d.todo.append(gpa, .{ .path = path, .file = remote, .local = local });
                    continue;
                },
            }
            if (remote.size != 0) try d.known.put(gpa, remote.id, path);
        }
    }

    fn inspect(d: *Download, parent: *Parent, path: Str, remote: *const Hub.File) !Action {
        const s = d.sync;
        const stat = parent.selectStat(s.io, d.root, path) catch |err| switch (err) {
            error.FileNotFound => return .{ .download = null },
            else => return err,
        };
        if (stat.kind != .file) return error.UnsafeDestination;
        if (try s.skipByTime(path, stat, remote)) return .skip;

        const key = Index.key(path, stat);
        const same_size = stat.size == remote.size;
        if (!same_size and (s.dry or @min(stat.size, remote.size) < reuse_min))
            return .{ .download = .{ .key = key } };

        const id = try s.cached(key) orelse blk: {
            const file = try parent.openFile(s.io, path);
            defer file.close(s.io);
            const result = try s.scanFile(file, stat.size, .{
                .progress = if (s.progress) |p| p.scanning(stat.size) else null,
            });
            if (s.progress) |p| p.finish();
            break :blk result.id;
        };
        if (!same_size or !xet.hash.eql(id, remote.id))
            return .{ .download = .{ .key = key, .id = id } };
        if (!s.checksum and remote.mtime != null) return .{ .touch = key };
        try s.remember(key, id);
        return .skip;
    }

    fn fetch(d: *Download, requests: []const Output) !void {
        if (d.client == null or d.sync.expiring()) {
            if (d.sync.cache and d.cache == null) d.cache = try xet.Cache.init(gpa, d.sync.io, .{});
            const fresh = try d.sync.hub.connect(false);
            if (d.client) |*client| client.deinit();
            d.client = fresh;
            if (d.cache) |*cache| d.client.?.cache = cache;
        }
        const jobs: usize = d.sync.jobs orelse if (requests.len == 1 or d.cache != null) 16 else 8;
        try d.client.?.downloadManyConcurrent(requests, jobs);
    }

    fn restore(d: *Download, batch: []const Want, targets: []Target, more: bool) !void {
        const s = d.sync;
        var opened: usize = 0;
        // Close borrowers before the target that owns their directory.
        defer while (opened != 0) {
            opened -= 1;
            targets[opened].close(s.io);
        };
        var last: Str = "";
        var dir = d.root;
        var requests: [batch_limit]Output = undefined;
        var count: usize = 0;
        for (batch, targets) |want, *target| {
            errdefer std.log.err("cannot restore {f}", .{std.zig.fmtString(want.path)});
            const path = Io.Dir.path.dirname(want.path) orelse "";
            const parent: Parent = if (std.mem.eql(u8, path, last))
                .{ .dir = dir }
            else
                try Parent.open(s.io, d.root, want.path, true);
            try target.open(s.io, parent, want);
            opened += 1;
            dir = parent.dir;
            last = path;
            if (try target.request(d, want, batch)) |output| {
                requests[count] = output;
                count += 1;
            }
        }
        if (count != 0) try d.fetch(requests[0..count]);

        // Check all sizes first. Commits are atomic per file, with no batch rollback.
        for (batch, targets) |want, *target| {
            try target.writer.interface.flush();
            if (target.writer.logicalPos() != want.file.size) return error.SizeMismatch;
        }
        for (batch, targets) |want, *target| {
            try target.commit(s, want);
            if (more and want.file.size != 0) try d.known.put(gpa, want.file.id, want.path);
        }
    }
};

const Target = struct {
    parent: Parent,
    tmp: Io.File.Atomic,
    base: ?Io.File,
    writer: Io.File.Writer,
    buffer: [8192]u8,

    fn open(t: *Target, io: Io, parent: Parent, want: Want) !void {
        t.base = null;
        t.parent = parent;
        errdefer t.parent.close(io);
        const name = Io.Dir.path.basename(want.path);
        const replace = want.local != null;
        t.tmp = if (!replace and want.file.size <= Sync.small_file)
            try parent.dir.createFileAtomic(io, name, .{})
        else
            try parent.createReadable(io, name, if (replace) Parent.private_file else .default_file);
        t.writer = t.tmp.file.writer(io, &t.buffer);
    }

    fn close(t: *Target, io: Io) void {
        if (t.base) |f| f.close(io);
        t.tmp.deinit(io);
        t.parent.close(io);
    }

    // Originals in this batch remain readable until every target is ready.
    // Never keep their paths in the cross-batch index after replacement.
    fn original(batch: []const Want, id: Hash) ?Str {
        for (batch) |want| {
            const local = want.local orelse continue;
            if (local.id) |old| if (xet.hash.eql(old, id)) return want.path;
        }
        return null;
    }

    // Empty files and verified local copies need no download.
    fn request(t: *Target, d: *Download, want: Want, batch: []const Want) !?Output {
        const s = d.sync;
        const id = want.file.id;
        const size = want.file.size;
        if (size == 0) {
            if (!xet.hash.eql(id, xet.hash.zero)) return error.InvalidEmptyFile;
            return null;
        }
        const writer = &t.writer.interface;
        if (d.known.get(id) orelse original(batch, id)) |src| {
            const parent = try Parent.open(s.io, d.root, src, false);
            defer parent.close(s.io);
            const file = try parent.openFile(s.io, src);
            defer file.close(s.io);
            const actual = try s.scanFile(file, size, .{ .writer = writer });
            if (xet.hash.eql(actual.id, id)) return null;
            _ = d.known.remove(id);
            try t.writer.seekTo(0);
        }
        var output: Output = .{ .id = id, .size = size, .writer = writer };
        if (want.base()) |previous| {
            t.base = try t.parent.openFile(s.io, want.path);
            output.base = .{ .file = t.base.?, .id = previous };
        }
        return output;
    }

    fn commit(t: *Target, s: *Sync, want: Want) !void {
        if (want.file.mtime) |mtime|
            try t.tmp.file.setTimestamps(s.io, .{ .modify_timestamp = .{ .new = mtime } });
        if (want.local) |prev| {
            const stat = try t.parent.stat(s.io, want.path);
            if (!xet.hash.eql(prev.key, Index.key(want.path, stat))) return error.DestinationChanged;
            try Parent.replace(s.io, &t.tmp, stat);
        } else try t.tmp.link(s.io);
        if (s.save_index) {
            const key = Index.key(want.path, try t.parent.stat(s.io, want.path));
            try s.remember(key, want.file.id);
        }
    }
};

test "large pull targets support readback before atomic commit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = Hub.File{ .size = 160 << 20, .id = xet.hash.zero, .mtime = null };
    for ([_]?Local{ null, .{ .key = xet.hash.zero } }) |local| {
        const want = Want{ .path = "model", .file = &file, .local = local };
        var target: Target = undefined;
        try target.open(io, .{ .dir = tmp.dir }, want);
        defer target.close(io);
        try std.testing.expectEqual(.positional, target.writer.mode);
        try target.tmp.file.writePositionalAll(io, "x", 0);
        var buf: [1]u8 = undefined;
        try std.testing.expectEqual(1, try target.tmp.file.readPositionalAll(io, &buf, 0));
        try std.testing.expectEqualStrings("x", &buf);
        if (local == null) {
            try tmp.dir.writeFile(io, .{ .sub_path = want.path, .data = "old" });
            try std.testing.expectError(error.PathAlreadyExists, target.tmp.link(io));
        } else {
            try std.testing.expectEqual(3, (try target.parent.stat(io, want.path)).size);
            try target.tmp.replace(io);
        }
    }
}

test "a batch with local bases keeps room for the extra files" {
    const file = Hub.File{ .size = reuse_min, .id = xet.hash.zero, .mtime = null };
    var todo: [batch_limit + 1]Want = @splat(.{ .path = "a", .file = &file, .local = null });
    const expect = std.testing.expectEqual;
    try expect(batch_limit, nextBatch(&todo).len);
    todo[72].local = .{ .key = file.id, .id = file.id };
    try expect(72, nextBatch(&todo).len);
    todo[0].local = .{ .key = file.id, .id = file.id };
    try expect(batch_limit / 2, nextBatch(&todo).len);
    try expect(1, nextBatch(todo[0..1]).len);
}

test "pull can swap two files without contacting the CAS" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var hub: Hub = .{ .http = .{ .allocator = gpa, .io = io }, .origin = "", .bearer = null };
    defer hub.http.deinit();
    var index: Index = .{};
    var sync: Sync = .{
        .io = io,
        .arena = a,
        .hub = &hub,
        .tree = .empty,
        .buffer = try a.create(Sync.Buffer),
        .index = &index,
        .load_index = false,
        .save_index = false,
        .dry = false,
        .cache = false,
        .checksum = true,
    };
    const paths = [_]Str{ "a", "b" };
    const bytes = [_]Str{ "one", "two" };
    for (paths, bytes, 0..) |path, data, i| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
        const id = try xet.hash.file(a, &.{.{ .hash = xet.hash.data(data), .size = data.len }});
        try sync.tree.put(a, paths[1 - i], .{ .id = id, .size = data.len, .mtime = null });
    }
    try run(&sync, tmp.dir);
    var buf: [4]u8 = undefined;
    for (paths, 0..) |path, i|
        try std.testing.expectEqualStrings(bytes[1 - i], try tmp.dir.readFile(io, path, &buf));
}
