const std = @import("std");
const Io = std.Io;
const xet = @import("xet");
const Hub = @import("Hub.zig");
const Paths = @import("Paths.zig");
const Parent = @import("Parent.zig");
const Sync = @import("Sync.zig");
const Index = @import("Index.zig");
const Str = []const u8;
const Hash = xet.Hash;
const Capture = Sync.Capture;
const gpa = std.heap.smp_allocator;

const Pending = struct {
    path: Str,
    key: Hash,
    size: u64,
    mtime: i64,
    cached: ?Hash,
    remote: ?*const Hub.File,

    fn needsComparison(item: Pending, checksum: bool) bool {
        const old = item.remote orelse return false;
        return item.size == old.size and (checksum or old.mtime == null);
    }

    fn before(_: void, a: Pending, b: Pending) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub const Source = struct { path: Str, stat: Io.File.Stat };

// Check explicit sources before creating a bucket. Reuse the stat for regular files.
pub fn sources(io: Io, arena: std.mem.Allocator, root: Io.Dir, paths: []const Str) ![]Source {
    const list = try arena.alloc(Source, paths.len);
    var parent = Parent{ .dir = root };
    defer parent.close(io);
    for (paths, list) |path, *item| {
        errdefer std.log.err("cannot scan {f}", .{std.zig.fmtString(path)});
        try parent.select(io, root, path);
        const stat = try parent.stat(io, path);
        item.* = .{ .path = path, .stat = stat };
    }
    return list;
}

const Scan = struct {
    sync: *Sync,
    root: Io.Dir,
    upload: Upload = .{},
    scratch: std.heap.ArenaAllocator = .init(gpa),
    batch: std.ArrayList(Pending) = .empty,

    fn deinit(scan: *Scan) void {
        scan.upload.deinit();
        scan.scratch.deinit();
        scan.batch.deinit(gpa);
    }

    fn flush(scan: *Scan) !void {
        if (scan.batch.items.len == 0) return;
        const s = scan.sync;
        if (!s.dry and scan.upload.known.count() == 0) try scan.upload.indexRemote(s.tree);
        std.mem.sortUnstable(Pending, scan.batch.items, {}, Pending.before);
        defer _ = scan.scratch.reset(.retain_capacity);
        defer scan.batch.clearRetainingCapacity();
        var parent = Parent{ .dir = scan.root };
        defer parent.close(s.io);
        for (scan.batch.items) |item| {
            errdefer std.log.err("cannot push {f}", .{std.zig.fmtString(item.path)});
            try scan.process(&parent, item);
        }
    }

    fn process(scan: *Scan, parent: *Parent, item: Pending) !void {
        const s = scan.sync;
        const compare = item.needsComparison(s.checksum);
        if (s.dry and !compare) return s.change(item.path, item.size);
        try parent.select(s.io, scan.root, item.path);
        const id = try scan.upload.resolve(s, parent.*, item);
        try s.remember(item.key, id);
        if (compare and xet.hash.eql(item.remote.?.id, id)) {
            s.same += 1;
            return;
        }
        s.change(item.path, item.size);
        if (s.dry) return;
        try scan.upload.batch.add(item.path, id, item.mtime);
        if (scan.upload.batch.count == 1000) try scan.upload.flush(s.hub, false);
    }

    fn add(scan: *Scan, path: Str, stat: Io.File.Stat) !void {
        const s = scan.sync;
        const remote = s.tree.getPtr(path);
        if (remote) |old| {
            if (try s.skipByTime(path, stat, old, .push)) {
                s.same += 1;
                return;
            }
        }
        const key = Index.key(path, stat);
        try scan.batch.append(gpa, .{
            .path = try scan.scratch.allocator().dupe(u8, path),
            .key = key,
            .size = stat.size,
            .mtime = stat.mtime.toMilliseconds(),
            .cached = s.index.old.get(key),
            .remote = remote,
        });
        if (scan.batch.items.len == 4096) try scan.flush();
    }

    fn walk(scan: *Scan, dir: Io.Dir, prefix: Str) !void {
        const io = scan.sync.io;
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        if (prefix.len != 0) {
            try buf.appendSlice(gpa, prefix);
            try buf.append(gpa, '/');
        }
        const start = buf.items.len;
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file and entry.kind != .unknown) continue;
            var path: Str = entry.path;
            if (start != 0) {
                buf.shrinkRetainingCapacity(start);
                try buf.appendSlice(gpa, path);
                path = buf.items;
            }
            errdefer std.log.err("cannot scan {f}", .{std.zig.fmtString(path)});
            try Paths.check(entry.path);
            const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.FileChanged;
            try scan.add(path, stat);
        }
    }
};

pub fn run(s: *Sync, root: Io.Dir, selected: []const Source) !void {
    var scan: Scan = .{ .sync = s, .root = root };
    defer scan.deinit();
    if (selected.len == 0) try scan.walk(root, "");
    for (selected) |item| switch (item.stat.kind) {
        .file => try scan.add(item.path, item.stat),
        .directory => {
            const dir = try Parent.openRoot(s.io, item.path, .iterate);
            defer dir.close(s.io);
            try scan.walk(dir, item.path);
        },
        else => continue,
    };
    try scan.flush();
    try scan.upload.flush(s.hub, true);
}

const Upload = struct {
    client: ?xet.Client = null,
    session: ?xet.Client.UploadSession = null,
    chunks: std.ArrayList(xet.chunker.Chunk) = .empty,
    nodes: std.ArrayList(xet.hash.Node) = .empty,
    known: xet.hash.Map(void) = .empty,
    sizes: std.AutoHashMapUnmanaged(u64, void) = .empty,
    batch: Hub.Batch = .{},

    fn deinit(u: *Upload) void {
        u.closeSession();
        u.batch.deinit();
        u.chunks.deinit(gpa);
        u.nodes.deinit(gpa);
        u.known.deinit(gpa);
        u.sizes.deinit(gpa);
    }

    // Publish only after every referenced object has reached the CAS.
    fn flush(u: *Upload, hub: *Hub, final: bool) !void {
        if (u.session) |*session| {
            if (final) try session.finish() else try session.flushBatch();
        }
        try u.batch.publish(hub);
    }

    fn indexRemote(u: *Upload, tree: Hub.Tree) !void {
        try u.known.ensureTotalCapacity(gpa, @intCast(tree.count()));
        for (tree.values()) |file| {
            u.known.putAssumeCapacity(file.id, {});
            try u.sizes.put(gpa, file.size, {});
        }
    }

    fn resolve(u: *Upload, s: *Sync, parent: Parent, item: Pending) !Hash {
        if (item.cached) |id| if (u.known.contains(id)) return id;
        const file = try parent.openFile(s.io, item.path);
        defer file.close(s.io);
        const id = try u.fileId(s, file, item);
        const current = Index.key(item.path, try file.stat(s.io));
        if (!xet.hash.eql(item.key, current)) return error.FileChanged;
        return id;
    }

    fn fileId(u: *Upload, s: *Sync, file: Io.File, item: Pending) !Hash {
        if (s.dry) return s.hashFile(file, item.size, null, .none);
        var base: ?Hash = null;
        if (item.remote) |old| {
            if (@min(item.size, old.size) > s.buffer.len) base = old.id;
        }
        // Scan only when an existing object or parts of the old version could be reused.
        var prepared: Capture = .none;
        if (item.cached == null and (base != null or u.sizes.contains(item.size))) {
            prepared = u.capture(item.size, s.buffer.len);
            const id = try s.hashFile(file, item.size, null, prepared);
            if (u.known.contains(id)) return id;
        }
        const id = try u.add(s, file, item.size, prepared, base);
        try u.known.put(gpa, id, {});
        return id;
    }

    fn capture(u: *Upload, size: u64, buf_len: usize) Capture {
        if (size <= buf_len) {
            u.chunks.clearRetainingCapacity();
            return .{ .chunks = &u.chunks };
        }
        u.nodes.clearRetainingCapacity();
        return .{ .nodes = &u.nodes };
    }

    fn closeSession(u: *Upload) void {
        if (u.session) |*session| session.deinit();
        if (u.client) |*client| client.deinit();
        u.session = null;
        u.client = null;
    }

    fn getSession(u: *Upload, s: *Sync) !*xet.Client.UploadSession {
        if (u.session) |*session| {
            if (!s.expiring()) return session;
            try u.flush(s.hub, true);
            u.closeSession();
        }
        u.client = try s.hub.connect(true);
        u.client.?.shard_cache = s.index.dir;
        u.session = try u.client.?.uploadSession(gpa, .{ .sha256 = false });
        u.session.?.upload_window = 8;
        return &u.session.?;
    }

    fn add(u: *Upload, s: *Sync, file: Io.File, size: u64, prepared: Capture, base: ?Hash) !Hash {
        const session = try u.getSession(s);
        session.first_chunk_probe = if (size < 256 << 10) .per_session else .per_file;
        switch (prepared) {
            .chunks => |chunks| return (try session.addChunks(chunks.items)).file_hash,
            .nodes => |nodes| if (nodes.items.len < Sync.max_nodes)
                return (try session.addIndexed(file, nodes.items, base)).file_hash,
            .none => {},
        }
        if (size <= s.buffer.len) {
            const data = s.buffer[0..@intCast(size)];
            if (try file.readPositionalAll(s.io, data, 0) != size) return error.FileChanged;
            return (try session.addBytes(data)).file_hash;
        }
        // Xet reads directly into its own buffer. Read-ahead here would copy the same bytes.
        var reader = file.reader(s.io, &.{});
        return (try session.addFile(&reader.interface)).file_hash;
    }
};
