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
const probe_min = 256 << 10;
const window = 8;
const prefix_size = 128 << 10; // One maximum-sized Xet chunk.

const Pending = struct {
    path: Str,
    name: Str,
    key: Hash,
    size: u64,
    mtime: i64,
    cached: ?Hash,
    remote: ?*const Hub.File,

    fn check(item: Pending, stat: Io.File.Stat) !void {
        if (!xet.hash.eql(item.key, Index.key(item.path, stat))) return error.FileChanged;
    }

    fn needsComparison(item: Pending, checksum: bool) bool {
        const old = item.remote orelse return false;
        return item.size == old.size and (checksum or old.mtime == null);
    }

    fn before(_: void, a: Pending, b: Pending) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub const Source = struct { path: Str, stat: Io.File.Stat, strip: usize };

// Check explicit sources before creating a bucket. Reuse the stat for regular files.
pub fn sources(io: Io, arena: std.mem.Allocator, root: Io.Dir, paths: []const Str) ![]Source {
    const list = try arena.alloc(Source, paths.len);
    // Each absolute source claims one top-level name in the bucket.
    var absolute: std.StringHashMapUnmanaged(void) = .empty;
    for (paths, list) |path, *item| {
        item.path = path;
        item.strip = 0;
        if (!Io.Dir.path.isAbsolute(path)) continue;
        const name = Io.Dir.path.basename(path);
        if ((try absolute.getOrPut(arena, name)).found_existing) return error.PathConflict;
        item.strip = path.len - name.len;
    }
    var parent = Parent{ .dir = root };
    defer parent.close(io);
    for (list) |*item| {
        const path = item.path;
        if (absolute.count() != 0 and item.strip == 0 and absolute.contains(std.mem.sliceTo(path, '/')))
            return error.PathConflict;
        errdefer std.log.err("cannot scan {f}", .{std.zig.fmtString(path)});
        try parent.select(io, root, path);
        item.stat = try parent.stat(io, path);
    }
    return list;
}

fn readPart(io: Io, file: Io.File, offset: u64, size: u64, buffer: []u8) !Str {
    const data = buffer[0..@min(size - offset, buffer.len)];
    if (try file.readPositionalAll(io, data, offset) != data.len) return error.FileChanged;
    return data;
}

// A contiguous file prefix. All chunks borrow the same upload buffer.
const Prefix = struct {
    chunks: []const xet.chunker.Chunk,
    tail: Str,
    len: usize,

    fn hash(io: Io, arena: std.mem.Allocator, data: Str, final: bool) anyerror!Prefix {
        var chunker: xet.chunker.Chunker = .init();
        defer chunker.deinit(gpa);
        var it: xet.chunker.Iterator = .{ .io = io, .input = data, .final = final };
        var chunks: std.ArrayList(xet.chunker.Chunk) = .empty;
        var used: usize = 0;
        while (try it.next(&chunker, gpa)) |chunk| {
            try chunks.append(arena, chunk);
            used += chunk.data.len;
        }
        return .{ .chunks = chunks.items, .tail = data[used..], .len = data.len };
    }

    fn upload(prefix: Prefix, scan: *Scan, parent: Parent, item: Pending, fallback: ?Hash) !Hash {
        const s = scan.sync;
        const io = s.io;
        const session = try scan.upload.getSession(s, item.size);
        session.fallback_chunk = fallback;
        defer session.fallback_chunk = null;
        if (prefix.len == item.size) {
            try item.check(try parent.stat(io, item.path));
            return (try session.addChunks(prefix.chunks)).file_hash;
        }

        // Resume at the unfinished chunk without reading the prefix twice.
        const file = try parent.openFile(io, item.path);
        defer file.close(io);
        try item.check(try file.stat(io));
        var dest: xet.Client.UploadSession.File = undefined;
        try session.beginFile(&dest);
        defer dest.deinit();
        try dest.publisher.writePrepared(prefix.chunks);
        try dest.write(prefix.tail);
        // Keep the remaining prefixes intact while streaming this file.
        if (session.read_buffer.len == 0) session.read_buffer = try gpa.alloc(u8, 8 << 20);
        var offset: u64 = prefix.len;
        while (offset < item.size) {
            const part = try readPart(io, file, offset, item.size, session.read_buffer);
            offset += part.len;
            if (offset == item.size) try dest.publisher.writeLast(part) else try dest.write(part);
        }
        const id = (try dest.finish()).file_hash;
        try item.check(try file.stat(io));
        return id;
    }
};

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
        const s = scan.sync;
        if (scan.batch.items.len == 0) return s.hub.waitCreated();
        if (!s.dry and scan.upload.known.count() == 0) try scan.upload.indexRemote(s.tree);
        std.mem.sortUnstable(Pending, scan.batch.items, {}, Pending.before);
        defer _ = scan.scratch.reset(.retain_capacity);
        defer scan.batch.clearRetainingCapacity();
        var parent = Parent{ .dir = scan.root };
        defer parent.close(s.io);
        var items = scan.batch.items;
        if (s.hub.creating != null) items = items[try scan.firstBatch(&parent)..];
        while (items.len != 0) {
            const n = scan.probeCount(items);
            if (n > 1) {
                const prefixes = try scan.prepare(&parent, items[0..n], s.buffer, null);
                try scan.send(&parent, items[0..n], prefixes);
                items = items[n..];
                continue;
            }
            const item = items[0];
            items = items[1..];
            errdefer std.log.err("cannot push {f}", .{std.zig.fmtString(item.path)});
            try scan.process(&parent, item);
        }
    }

    // Leave cached files, comparisons and indexed updates on their usual paths.
    fn probeCount(scan: *Scan, items: []const Pending) usize {
        const s = scan.sync;
        if (s.dry or items.len < 2 or items[0].size < probe_min) return 0;
        // Prepare whole files together when they fit. Read just the heads
        // for initial shard discovery or to overlap slow network probes.
        const probe = scan.upload.session == null or scan.upload.lookAhead();
        var count: usize = 0;
        var left = s.buffer.len;
        for (items[0..@min(items.len, window)]) |item| {
            if (item.size < probe_min or item.cached != null or item.remote != null or
                scan.upload.sizes.contains(item.size)) break;
            const size = if (probe) prefix_size else item.size;
            if (size > left) break;
            left -= @intCast(size);
            count += 1;
        }
        return count;
    }

    fn connect(scan: *Scan, ready: *std.atomic.Value(bool)) !void {
        defer ready.store(true, .monotonic);
        try scan.sync.hub.waitCreated();
        _ = try scan.upload.openSession(scan.sync);
    }

    // Only a nonempty first batch needs a write token. Hash up to one upload
    // buffer while the Hub finishes creation and issues that token.
    fn firstBatch(scan: *Scan, parent: *Parent) !usize {
        const s = scan.sync;
        const buffer = try gpa.alloc(u8, 8 << 20);
        defer gpa.free(buffer);
        var ready = std.atomic.Value(bool).init(false);
        var task = s.io.async(connect, .{ scan, &ready });
        const work = scan.prepare(parent, scan.batch.items, buffer, &ready);
        try task.await(s.io);
        const prefixes = try work;
        try scan.send(parent, scan.batch.items[0..prefixes.len], prefixes);
        return prefixes.len;
    }

    fn send(
        scan: *Scan,
        parent: *Parent,
        items: []const Pending,
        prefixes: []const Prefix,
    ) !void {
        const s = scan.sync;
        var next: usize = 0;
        for (items, prefixes, 0..) |item, prefix, i| {
            if (i >= next and item.size >= probe_min and scan.upload.lookAhead()) {
                next = @min(items.len, i + window);
                try scan.upload.prefetch(s, items[i..next], prefixes[i..next]);
            }
            errdefer std.log.err("cannot push {f}", .{std.zig.fmtString(item.path)});
            try parent.select(s.io, scan.root, item.path);
            if (item.cached) |id| if (scan.upload.known.contains(id)) {
                try scan.record(item, id, false);
                continue;
            };
            const last = prefixes[prefixes.len - 1];
            const fallback = if (i == 0 and items.len > 1 and items[items.len - 1].size >= probe_min and
                last.chunks.len != 0) last.chunks[0].hash else null;
            const id = try prefix.upload(scan, parent.*, item, fallback);
            try scan.upload.known.put(gpa, id, {});
            try scan.record(item, id, false);
        }
    }

    fn prepare(
        scan: *Scan,
        parent: *Parent,
        items: []const Pending,
        buffer: []u8,
        ready: ?*const std.atomic.Value(bool),
    ) ![]const Prefix {
        const s = scan.sync;
        const arena = scan.scratch.allocator();
        const limit = if (ready == null) buffer.len / items.len else buffer.len;
        var jobs: [window]Io.Future(anyerror!Prefix) = undefined;
        var active: usize = 0;
        errdefer for (jobs[0..active]) |*job| {
            _ = job.cancel(s.io) catch {};
        };
        var space = buffer;
        var prefixes: std.ArrayList(Prefix) = .empty;
        for (items) |item| {
            if (space.len == 0) break;
            if (ready) |done| if (done.load(.monotonic)) break;
            errdefer std.log.err("cannot push {f}", .{std.zig.fmtString(item.path)});
            try parent.select(s.io, scan.root, item.path);
            const file = try parent.openFile(s.io, item.path);
            defer file.close(s.io);
            const dest = space[0..@min(limit, space.len)];
            const data = try readPart(s.io, file, 0, item.size, dest);
            try item.check(try file.stat(s.io));
            if (ready == null) {
                jobs[active] = s.io.async(Prefix.hash, .{ s.io, arena, data, data.len == item.size });
                active += 1;
            } else try prefixes.append(arena, try Prefix.hash(s.io, arena, data, data.len == item.size));
            space = space[data.len..];
        }
        if (active > 0) {
            try prefixes.resize(arena, active);
            while (active > 0) {
                active -= 1;
                prefixes.items[active] = try jobs[active].await(s.io);
            }
        }
        return prefixes.items;
    }

    fn process(scan: *Scan, parent: *Parent, item: Pending) !void {
        const s = scan.sync;
        const compare = item.needsComparison(s.checksum);
        if (s.dry and !compare) return s.change(item.name, item.size);
        try parent.select(s.io, scan.root, item.path);
        const id = try scan.upload.resolve(s, parent.*, item);
        try scan.record(item, id, compare);
    }

    fn record(scan: *Scan, item: Pending, id: Hash, compare: bool) !void {
        const s = scan.sync;
        try s.remember(item.key, id);
        if (compare and xet.hash.eql(item.remote.?.id, id)) {
            s.same += 1;
            return;
        }
        s.change(item.name, item.size);
        if (s.dry) return;
        try scan.upload.batch.add(item.name, id, item.mtime);
        if (scan.upload.batch.count == 1000) try scan.upload.flush(s.hub, false);
    }

    fn add(scan: *Scan, path: Str, stat: Io.File.Stat, strip: usize) !void {
        const s = scan.sync;
        const remote = s.tree.getPtr(path[strip..]);
        if (remote) |old| {
            if (try s.skipByTime(path, stat, old, .push)) {
                s.same += 1;
                return;
            }
        }
        const key = Index.key(path, stat);
        const owned = try scan.scratch.allocator().dupe(u8, path);
        try scan.batch.append(gpa, .{
            .path = owned,
            .name = owned[strip..],
            .key = key,
            .size = stat.size,
            .mtime = stat.mtime.toMilliseconds(),
            .cached = s.index.old.get(key),
            .remote = remote,
        });
        if (scan.batch.items.len == 4096) try scan.flush();
    }

    fn walk(scan: *Scan, dir: Io.Dir, prefix: Str, strip: usize) !void {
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
            if (start != 0 or Io.Dir.path.sep != '/') {
                buf.shrinkRetainingCapacity(start);
                try buf.appendSlice(gpa, path);
                if (Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, buf.items[start..], Io.Dir.path.sep, '/');
                path = buf.items;
            }
            errdefer std.log.err("cannot scan {f}", .{std.zig.fmtString(path)});
            try Paths.check(path[start..]);
            const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.FileChanged;
            try scan.add(path, stat, strip);
        }
    }
};

pub fn run(s: *Sync, root: Io.Dir, selected: []const Source) !void {
    var scan: Scan = .{ .sync = s, .root = root };
    defer scan.deinit();
    if (selected.len == 0) try scan.walk(root, "", 0);
    for (selected) |item| switch (item.stat.kind) {
        .file => try scan.add(item.path, item.stat, item.strip),
        .directory => {
            const dir = try Parent.openRoot(s.io, item.path, .iterate);
            defer dir.close(s.io);
            try scan.walk(dir, item.path, item.strip);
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
        try u.batch.wait();
        if (u.session) |*session| {
            if (final) try session.finish() else try session.flushBatch();
        }
        try u.batch.publish(hub);
        if (final) try u.batch.wait();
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
        try item.check(try file.stat(s.io));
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

    // A hit may cover the whole batch. Wait for two slow misses before
    // spending extra connections on parallel probes.
    fn lookAhead(u: *Upload) bool {
        if (u.session) |*session| return session.probeWait().toMilliseconds() >= 2;
        return false;
    }

    fn prefetch(u: *Upload, s: *Sync, items: []const Pending, prefixes: []const Prefix) !void {
        var hashes: [window]Hash = undefined;
        var n: usize = 0;
        for (items, prefixes) |item, prefix| {
            if (item.size < probe_min or prefix.chunks.len == 0) continue;
            if (item.cached) |id| if (u.known.contains(id)) continue;
            hashes[n] = prefix.chunks[0].hash;
            n += 1;
        }
        if (n < 2) return;
        const session = try u.getSession(s, items[0].size);
        try session.prefetchChunks(hashes[0..n]);
    }

    fn getSession(u: *Upload, s: *Sync, size: u64) !*xet.Client.UploadSession {
        const session = try u.openSession(s);
        session.first_chunk_probe = if (size < probe_min) .adaptive else .per_file;
        return session;
    }

    // A file can fill an Xorb before the next explicit flush.
    fn waitBatch(context: *anyopaque) !void {
        const batch: *Hub.Batch = @ptrCast(@alignCast(context));
        try batch.wait();
    }

    fn openSession(u: *Upload, s: *Sync) !*xet.Client.UploadSession {
        if (u.session) |*session| {
            if (!s.expiring()) return session;
            try u.flush(s.hub, true);
            u.closeSession();
        }
        u.client = try s.hub.connect(true);
        u.client.?.shard_cache = s.index.dir;
        u.session = try u.client.?.uploadSession(gpa, .{ .sha256 = false });
        u.session.?.upload_window = window;
        u.session.?.before_upload = .{ .context = &u.batch, .call = waitBatch };
        return &u.session.?;
    }

    fn add(u: *Upload, s: *Sync, file: Io.File, size: u64, prepared: Capture, base: ?Hash) !Hash {
        const session = try u.getSession(s, size);
        switch (prepared) {
            .chunks => |chunks| return (try session.addChunks(chunks.items)).file_hash,
            .nodes => |nodes| if (nodes.items.len < Sync.max_nodes)
                return (try session.addIndexed(file, nodes.items, base)).file_hash,
            .none => {},
        }
        if (size <= s.buffer.len) {
            const data = try readPart(s.io, file, 0, size, s.buffer);
            return (try session.addBytes(data)).file_hash;
        }
        // Xet reads directly into its own buffer. Read-ahead here would copy the same bytes.
        var reader = file.reader(s.io, &.{});
        return (try session.addFile(&reader.interface)).file_hash;
    }
};
