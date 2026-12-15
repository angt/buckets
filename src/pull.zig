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
const LocalFiles = xet.hash.Map(Str);

const Want = struct {
    path: Str,
    file: *const Hub.File,
    local_key: ?Hash = null,
    base: ?Hash = null,
};

const Action = enum { skip, touch, download };

fn inspect(s: *Sync, root: Io.Dir, parent: *Parent, want: *Want) !Action {
    try parent.select(s.io, root, want.path);
    const stat = try parent.stat(s.io, want.path);
    if (stat.kind != .file) return error.UnsafeDestination;
    if (try s.skipByTime(want.path, stat, want.file, .pull)) return .skip;

    const key = Index.key(want.path, stat);
    want.local_key = key;
    const same_size = stat.size == want.file.size;
    const reuse = !s.dry and @min(stat.size, want.file.size) >= 256 << 10;
    if (!same_size and !reuse) return .download;
    const id = s.index.old.get(key) orelse blk: {
        const file = try parent.openFile(s.io, want.path);
        defer file.close(s.io);
        break :blk try s.hashFile(file, stat.size, null, .none);
    };
    if (!same_size or !xet.hash.eql(id, want.file.id)) {
        if (reuse) want.base = id;
        return .download;
    }
    if (s.checksum or want.file.mtime == null) {
        try s.remember(key, id);
        return .skip;
    }
    if (!s.dry) try touch(s, parent.*, want.*);
    return .touch;
}

fn touch(s: *Sync, parent: Parent, want: Want) !void {
    const file = try parent.openFile(s.io, want.path);
    defer file.close(s.io);
    const key = Index.key(want.path, try file.stat(s.io));
    if (!xet.hash.eql(want.local_key.?, key)) return error.DestinationChanged;
    try file.setTimestamps(s.io, .{ .modify_timestamp = .{ .new = want.file.mtime.? } });
    if (s.save_index) try s.remember(Index.key(want.path, try file.stat(s.io)), want.file.id);
}

fn planDownloads(s: *Sync, dir: Io.Dir, known: *LocalFiles) ![]Want {
    var plan: std.ArrayList(Want) = .empty;
    var parent = Parent{ .dir = dir };
    defer parent.close(s.io);
    for (s.tree.keys(), s.tree.values()) |path, *remote| {
        errdefer std.log.err("cannot pull {f}", .{std.zig.fmtString(path)});
        var want: Want = .{ .path = path, .file = remote };
        const action = inspect(s, dir, &parent, &want) catch |err| switch (err) {
            error.FileNotFound => .download,
            else => return err,
        };
        if (action == .skip) s.same += 1 else s.change(path, remote.size);
        if (s.dry) continue;
        if (action == .download) {
            try plan.append(s.arena, want);
        } else try known.put(s.arena, remote.id, path);
    }
    return plan.items;
}

const batch_limit = 96;

// Files with a local base may need two open files during the transfer.
fn nextBatch(todo: []Want) []Want {
    const batch = todo[0..@min(batch_limit, todo.len)];
    const half = @min(batch.len, batch_limit / 2);
    for (batch, 0..) |want, i| {
        if (want.base != null) return batch[0..@max(i, half)];
    }
    return batch;
}

pub fn run(s: *Sync, root: ?Io.Dir) !void {
    const dir = root orelse {
        // Dry run into a directory that does not exist yet.
        for (s.tree.keys(), s.tree.values()) |path, remote| s.change(path, remote.size);
        return;
    };
    var known: LocalFiles = .empty;
    var todo = try planDownloads(s, dir, &known);
    if (todo.len == 0) return;
    var download: Download = .{
        .sync = s,
        .root = dir,
        .known = known,
        .targets = try s.arena.alloc(Target, @min(todo.len, batch_limit)),
        .cache = if (s.cache) try xet.Cache.init(gpa, s.io, .{}) else null,
    };
    defer download.deinit();
    while (todo.len != 0) {
        const batch = nextBatch(todo);
        try download.restore(batch, todo.len > batch.len);
        todo = todo[batch.len..];
    }
}

const Download = struct {
    sync: *Sync,
    root: Io.Dir,
    known: LocalFiles,
    targets: []Target,
    cache: ?xet.Cache,
    client: ?xet.Client = null,

    fn deinit(d: *Download) void {
        if (d.client) |*client| client.deinit();
        if (d.cache) |*cache| cache.deinit();
    }

    fn fetch(d: *Download, requests: []Output, writer: *Io.File.Writer) !void {
        if (d.client == null or d.sync.expiring()) {
            const fresh = try d.sync.hub.connect(false);
            if (d.client) |*client| client.deinit();
            d.client = fresh;
            if (d.cache) |*cache| d.client.?.cache = cache;
        }
        const client = &d.client.?;
        if (requests.len > 1) return client.downloadManyConcurrent(requests, if (d.cache == null) 8 else 16);
        const req = requests[0];
        _ = try client.download(req.id, writer, .{ .window = 16, .base = req.base });
    }

    fn restore(d: *Download, batch: []const Want, more: bool) !void {
        const s = d.sync;
        const targets = d.targets[0..batch.len];
        var opened: usize = 0;
        // Close borrowers before the target that owns their directory.
        defer while (opened != 0) {
            opened -= 1;
            targets[opened].close(s.io);
        };
        var last: Str = "";
        var dir = d.root;
        var requests: [batch_limit]Output = undefined;
        var single: ?*Io.File.Writer = null;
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
            if (try target.request(s, d.root, want, &d.known)) |output| {
                single = &target.writer;
                requests[count] = output;
                count += 1;
            }
        }
        if (single) |writer| try d.fetch(requests[0..count], writer);

        // Validate the entire batch before making any of its temporary files visible.
        for (batch, targets) |want, *target| {
            try target.writer.interface.flush();
            if (target.writer.logicalPos() != want.file.size) return error.SizeMismatch;
        }
        for (batch, targets) |want, *target| {
            try target.commit(s, want);
            if (more) try d.known.put(s.arena, want.file.id, want.path);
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
        const replace = want.local_key != null;
        t.tmp = try t.parent.dir.createFileAtomic(io, Io.Dir.path.basename(want.path), .{
            .replace = replace,
            .permissions = if (replace) Parent.private_file else .default_file,
        });
        t.writer = t.tmp.file.writer(io, &t.buffer);
    }

    fn close(t: *Target, io: Io) void {
        if (t.base) |f| f.close(io);
        t.tmp.deinit(io);
        t.parent.close(io);
    }

    // Empty files and verified local copies need no download.
    fn request(t: *Target, s: *Sync, root: Io.Dir, want: Want, known: *LocalFiles) !?Output {
        const id = want.file.id;
        const size = want.file.size;
        if (size == 0) {
            if (!xet.hash.eql(id, xet.hash.zero)) return error.InvalidEmptyFile;
            return null;
        }
        const writer = &t.writer.interface;
        if (known.get(id)) |src| {
            const parent = try Parent.open(s.io, root, src, false);
            defer parent.close(s.io);
            const file = try parent.openFile(s.io, src);
            defer file.close(s.io);
            const actual = try s.hashFile(file, size, writer, .none);
            if (xet.hash.eql(actual, id)) return null;
            _ = known.remove(id);
            try t.writer.seekTo(0);
        }
        var output: Output = .{ .id = id, .size = size, .writer = writer };
        if (want.base) |previous| {
            t.base = try t.parent.openFile(s.io, want.path);
            output.base = .{ .file = t.base.?, .id = previous };
        }
        return output;
    }

    fn commit(t: *Target, s: *Sync, want: Want) !void {
        if (want.file.mtime) |mtime|
            try t.tmp.file.setTimestamps(s.io, .{ .modify_timestamp = .{ .new = mtime } });
        if (want.local_key) |prev| {
            const stat = try t.parent.stat(s.io, want.path);
            if (!xet.hash.eql(prev, Index.key(want.path, stat))) return error.DestinationChanged;
            try Parent.replace(s.io, &t.tmp, stat);
        } else try t.tmp.link(s.io);
        if (s.save_index) {
            const key = Index.key(want.path, try t.parent.stat(s.io, want.path));
            try s.remember(key, want.file.id);
        }
    }
};

test "a batch with local bases keeps room for the extra files" {
    const file = Hub.File{ .size = 1, .id = xet.hash.zero, .mtime = null };
    var todo: [batch_limit + 1]Want = @splat(.{ .path = "a", .file = &file });
    const expect = std.testing.expectEqual;
    try expect(batch_limit, nextBatch(&todo).len);
    todo[72].base = file.id;
    try expect(72, nextBatch(&todo).len);
    todo[0].base = file.id;
    try expect(batch_limit / 2, nextBatch(&todo).len);
    try expect(1, nextBatch(todo[0..1]).len);
}
