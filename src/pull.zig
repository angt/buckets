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
const probe_min = 16 << 10;
const large_search = 256 << 20;

const Local = struct {
    key: Hash,
    id: ?Hash = null,
    size: u64 = 0,
    nodes: []const xet.hash.Node = &.{},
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
const small_limit = 4 * batch_limit;
// Keep paths and writers together, away from untouched payload pages.
const stage_bytes = @sizeOf(Sync.Buffer) - (1 << 20);

// Files with a local base may need two open files during the transfer.
fn nextBatch(todo: []const Want) []const Want {
    const batch = todo[0..@min(batch_limit, todo.len)];
    const half = @min(batch.len, batch_limit / 2);
    for (batch, 0..) |want, i| {
        if (want.base() != null) return batch[0..@max(i, half)];
    }
    return batch;
}

// An ordinary target may keep its parent and a base open. Leave room for
// the transport. Staged batches only open a file while writing its contents.
fn targetLimit() usize {
    if (std.posix.rlimit_resource == void) return batch_limit;
    const limit = std.posix.getrlimit(.NOFILE) catch return batch_limit;
    return @intCast(std.math.clamp(limit.cur / 3, 1, batch_limit));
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
    if (!s.dry and s.tree.count() > 1) {
        d.fresh = d.isEmpty() catch |err| blk: {
            try Download.optional(err);
            break :blk false;
        };
    }
    try d.plan();
    var todo: []const Want = d.todo.items;
    if (todo.len == 0) return;
    if (!d.fresh) try d.discover(todo);
    if (s.progress) |p| p.total.store(p.completed +| sizeOf(todo), .monotonic);
    var targets: []Target = &.{};
    var buffers: [][8192]u8 = &.{};
    while (todo.len != 0) {
        const small = d.smallBatch(todo);
        if (small == null and targets.len == 0) {
            const n = if (todo.len == 1) 1 else @min(todo.len, targetLimit());
            targets = try s.arena.alloc(Target, n);
            buffers = try s.arena.alloc([8192]u8, n);
        }
        const batch = small orelse nextBatch(todo[0..@min(todo.len, targets.len)]);
        if (s.progress) |p| p.begin(sizeOf(batch));
        if (small != null)
            try d.restoreSmall(batch, batch.len != todo.len)
        else
            try d.restore(batch, targets[0..batch.len], buffers[0..batch.len], todo.len - batch.len);
        todo = todo[batch.len..];
        if (s.progress) |p| p.finish();
    }
}

const Download = struct {
    sync: *Sync,
    root: Io.Dir,
    fresh: bool = false,
    todo: std.ArrayList(Want) = .empty,
    known: xet.hash.Map(Str) = .empty,
    candidates: std.AutoHashMapUnmanaged(u64, *Candidate) = .empty,
    before_hint: ?*Candidate = null,
    // Ranges may be requested concurrently. A batch borrows its donors.
    mutex: Io.Mutex = .init,
    opened: xet.hash.Map(Io.File) = .empty,
    pinned: xet.hash.Map(Io.File) = .empty,
    remaining: xet.hash.Map(usize) = .empty,
    // Bound node copies across the entire pull, independently of file count.
    nodes_left: usize = 128 * 1024,
    cache: ?xet.Cache = null,
    client: ?xet.Client = null,

    fn deinit(d: *Download) void {
        if (d.client) |*client| client.deinit();
        if (d.cache) |*cache| cache.deinit();
        d.clearOpened();
        d.opened.deinit(gpa);
        var it = d.pinned.valueIterator();
        while (it.next()) |file| file.close(d.sync.io);
        d.pinned.deinit(gpa);
        d.remaining.deinit(gpa);
        d.candidates.deinit(gpa);
        d.known.deinit(gpa);
        d.todo.deinit(gpa);
    }

    // A fresh tree has no destinations to stat or donors to discover.
    fn isEmpty(d: *Download) !bool {
        const io = d.sync.io;
        const dir = try d.root.openDir(io, ".", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterateAssumeFirstIteration();
        return try it.next(io) == null;
    }

    fn plan(d: *Download) !void {
        const s = d.sync;
        if (d.fresh) try d.todo.ensureTotalCapacityPrecise(gpa, s.tree.count());
        var parent = Parent{ .dir = d.root };
        defer parent.close(s.io);
        for (s.tree.keys(), s.tree.values()) |path, *remote| {
            errdefer std.log.err("cannot pull {f}", .{std.zig.fmtString(path)});
            const action: Action = if (d.fresh) .{ .download = null } else try d.inspect(&parent, path, remote);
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

    fn keepNodes(d: *Download, data: xet.Scan.Data) ![]const xet.hash.Node {
        if (data != .nodes) return &.{};
        d.nodes_left -= data.nodes.len;
        return d.sync.arena.dupe(xet.hash.Node, data.nodes);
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
            return .{ .download = .{ .key = key, .size = stat.size } };

        var nodes: []const xet.hash.Node = &.{};
        const id = try s.cached(key) orelse blk: {
            const file = try parent.openFile(s.io, path);
            defer file.close(s.io);
            if (s.progress) |p| p.begin(stat.size);
            const keep = !s.dry and remote.size >= reuse_min and d.nodes_left != 0;
            const result = try s.scanFile(file, stat.size, if (keep) .{ .retain = .{ .nodes = d.nodes_left } } else .{});
            if (s.progress) |p| p.finish();
            if (!xet.hash.eql(result.id, remote.id)) nodes = try d.keepNodes(result.data);
            break :blk result.id;
        };
        if (!same_size or !xet.hash.eql(id, remote.id))
            return .{ .download = .{ .key = key, .id = id, .nodes = nodes } };
        if (!s.checksum and remote.mtime != null) return .{ .touch = key };
        try s.remember(key, id);
        return .skip;
    }

    const Candidate = struct { path: Str, next: ?*Candidate };

    // Optional sources must never make an otherwise valid pull fail.
    fn optional(err: anyerror) !void {
        switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => {},
        }
    }

    fn offer(d: *Download, path: Str, size: u64) !void {
        const slot = try d.candidates.getOrPut(gpa, size);
        const item = try d.sync.arena.create(Candidate);
        item.* = .{ .path = path, .next = if (slot.found_existing) slot.value_ptr.* else null };
        slot.value_ptr.* = item;
    }

    fn discover(d: *Download, todo: []const Want) !void {
        const s = d.sync;
        for (todo) |want| {
            if (want.local) |local| {
                if (local.id) |id| {
                    _ = try d.known.getOrPutValue(gpa, id, want.path);
                } else if (local.size != 0) try d.offer(want.path, local.size);
            }
        }
        var largest: u64 = 0;
        for (todo, 0..) |want, i| {
            if (d.known.contains(want.file.id)) {
                if (todo.len > batch_limit / 2) try d.remaining.put(gpa, want.file.id, i);
            } else largest = @max(largest, want.file.size);
        }
        if (largest == 0) return;

        // Walk only for unresolved files. Hash a candidate lazily, once, when
        // a requested file or a reconstruction actually needs this size.
        // Once a single small file has a large search, let the probes
        // classify remaining regular files at open time.
        const defer_sizes = todo.len == 1 and largest >= probe_min and largest < 64 << 10;
        const basename = if (defer_sizes) Io.Dir.path.basename(todo[0].path) else "";
        const time = if (defer_sizes) todo[0].file.mtime else null;
        var hint: ?Str = null;
        var previous: ?*Candidate = null;
        var matching: u64 = 0;
        var dirs: std.ArrayList(Str) = .empty;
        defer dirs.deinit(gpa);
        try dirs.append(gpa, ".");
        while (dirs.pop()) |name| {
            const dir = Parent.openRoot(s.io, d.root, name, .iterate) catch |err| {
                try optional(err);
                continue;
            };
            defer dir.close(s.io);
            var iter = dir.iterateAssumeFirstIteration();
            while (iter.next(s.io) catch |err| {
                try optional(err);
                break;
            }) |entry| {
                if (entry.kind != .file and entry.kind != .directory and entry.kind != .unknown) continue;
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const path = if (std.mem.eql(u8, name, ".")) entry.name else std.fmt.bufPrint(&buf, "{s}/{s}", .{ name, entry.name }) catch continue;
                if (s.tree.contains(path)) continue;
                if (defer_sizes and matching >= large_search and entry.kind == .file) {
                    try d.offer(try s.arena.dupe(u8, path), largest);
                    continue;
                }
                const stat = dir.statFile(s.io, entry.name, .{ .follow_symlinks = false }) catch |err| {
                    try optional(err);
                    continue;
                };
                if (stat.kind == .directory) {
                    try dirs.append(gpa, try s.arena.dupe(u8, path));
                } else if (stat.kind == .file and stat.size != 0 and stat.size <= largest) {
                    if (stat.size == largest) matching +|= largest;
                    const saved = try s.arena.dupe(u8, path);
                    // Remember one likely rename using only metadata we already have.
                    if (defer_sizes and hint == null and stat.size == largest and
                        (std.mem.eql(u8, entry.name, basename) or
                            (time != null and @abs(stat.mtime.nanoseconds - time.?.nanoseconds) < std.time.ns_per_ms)))
                    {
                        hint = saved;
                        previous = d.candidates.get(largest);
                    } else try d.offer(saved, stat.size);
                }
            }
        }
        if (hint) |path| {
            try d.offer(path, largest);
            const first = d.candidates.get(largest).?;
            // Preserve the original first choice if another file followed the hint.
            if (first.next != previous) {
                std.mem.swap(Str, &first.path, &first.next.?.path);
                d.before_hint = first;
            }
        }
    }

    fn open(d: *Download, path: Str, size: u64) !Io.File {
        return d.openCandidate(path, size, null);
    }

    fn openCandidate(d: *Download, path: Str, size: u64, smaller: ?*u64) !Io.File {
        const io = d.sync.io;
        const parent = try Parent.open(io, d.root, path, false);
        defer parent.close(io);
        const stat = try parent.stat(io, path);
        if (stat.kind != .file) return error.FileChanged;
        if (stat.size != size) {
            // The caller can still offer smaller files for Xorb reuse.
            if (smaller) |p| p.* = if (stat.size < size) stat.size else 0;
            return error.FileChanged;
        }
        return parent.openFile(io, path);
    }

    // A one-byte reconstruction plan describes a chunk without downloading
    // any payload. Keep scanning until the metadata arrives, if it ever does.
    const Cut = struct {
        id: ?Hash = null,
        group: Io.Group = .init,
        ready: Io.Event = .unset,
        offset: u64 = undefined,
        len: usize = undefined,
        single: bool = false,
        leaf: ?Hash = null,

        const min = 8 << 10;
        const max = xet.Scan.max_chunk_size;

        fn init(d: *Download, id: Hash, size: u64) Cut {
            // Reserve the extra request for a large search. A smaller file
            // could still be a whole Xorb of another target.
            if (size < probe_min) return .{};
            var item = d.candidates.get(size) orelse return .{};
            var count: u64 = 1;
            while (count < 8 or count *| size < large_search) : (count += 1)
                item = item.next orelse return .{};
            for (d.todo.items) |want| {
                if (want.file.size >= size and !xet.hash.eql(want.file.id, id)) return .{};
            }
            return .{ .id = id };
        }

        fn lookup(c: *Cut, d: *Download, size: u64) void {
            const client = d.connect() catch return;
            // Avoid common headers and leave room for a non-final chunk.
            const pos = @min(size / 2, size -| (max + 1));
            var owned = client.getPlan(c.id.?, .{ .start = pos, .end = pos }) catch return;
            defer owned.deinit(client.allocator);
            const info = owned.plan;
            if (info.terms.len != 1 or info.offset_into_first_range > pos) return;
            const term = info.terms[0];
            if (term.range.end - term.range.start != 1 or
                info.offset_into_first_range >= term.unpacked_length) return;
            // Only a whole, single-chunk Xorb names the leaf directly.
            // A packed file can start at zero too, so validate the root once.
            if (term.range.start == 0 and term.unpacked_length == size) {
                const node: xet.hash.Node = .{ .hash = term.hash, .size = size };
                const file_id = xet.hash.file(gpa, &.{node}) catch return;
                if (xet.hash.eql(file_id, c.id.?)) c.leaf = term.hash;
            }
            c.publish(d.sync.io, size, pos - info.offset_into_first_range, term.unpacked_length);
        }

        fn publish(c: *Cut, io: Io, size: u64, begin: u64, len: usize) void {
            if (begin != 0 and begin < min) return;
            if (len < min or len > max or len > size -| begin) return;
            // EOF is useful only when the chunk spans the whole file.
            c.single = len == size;
            if (!c.single and begin + len == size) return;
            // A natural cut depends only on the trailing Gear window.
            // A forced cut at the size limit requires the entire chunk.
            c.len = if (c.single or len == max) len else min;
            c.offset = begin + len - c.len;
            c.ready.set(io);
        }

        // A negative entry is specific to both the local stat key and the
        // requested ID. Never put it in the file identity namespace.
        fn missKey(key: Hash) Hash {
            return xet.hash.keyed(key, "buckets miss");
        }

        fn rejects(c: *const Cut, s: *Sync, key: Hash, file: Io.File, buf: []u8) !bool {
            const id = c.id orelse return false;
            if (s.index.old.count() != 0) {
                if (s.index.get(missKey(key))) |miss| if (xet.hash.eql(id, miss)) return true;
            }
            if (!c.ready.isSet()) return false;
            const bytes = buf[0..c.len];
            const n = file.readPositionalAll(s.io, bytes, c.offset) catch |err| {
                try optional(err);
                return false;
            };
            if (n != bytes.len) return false;
            // A one-chunk target must match the ID of this single leaf.
            // Skip chunk discovery on misses. Verify survivors as usual.
            if (c.single) {
                const node: xet.hash.Node = .{ .hash = xet.hash.data(bytes), .size = bytes.len };
                if (c.leaf) |leaf| return !xet.hash.eql(leaf, node.hash);
                return !xet.hash.eql(id, try xet.hash.file(gpa, &.{node}));
            }
            return !xet.chunker.isCompleteChunk(bytes);
        }

        fn remember(c: *const Cut, s: *Sync, key: Hash) !void {
            if (s.save_index) try s.remember(missKey(key), c.id.?);
        }
    };

    const Probe = struct {
        path: Str,
        smaller: u64 = 0,
        result: anyerror!Match = undefined,

        const Match = struct { key: Hash, id: ?Hash };

        fn identify(
            d: *Download,
            item: *Probe,
            size: u64,
            scan: *xet.Scan,
            bytes: []u8,
            cut: *const Cut,
        ) !Match {
            const s = d.sync;
            const path = item.path;
            const file = try d.openCandidate(path, size, &item.smaller);
            defer file.close(s.io);
            // With no index, check the payload before computing a stat key.
            const indexed = s.save_index or s.index.old.count() != 0;
            if (!indexed and try cut.rejects(s, xet.hash.zero, file, bytes))
                return .{ .key = xet.hash.zero, .id = null };
            const stat = try file.stat(s.io);
            if (stat.size != size) return error.FileChanged;
            const key = Index.key(path, stat);
            const id = s.index.get(key) orelse blk: {
                if (indexed and try cut.rejects(s, key, file, bytes))
                    return .{ .key = Cut.missKey(key), .id = null };
                const result = try scan.file(s.io, file, size, bytes, .{
                    .compute = .{ .io = s.io, .lanes = 1 },
                    .progress = if (s.progress) |p| &p.local else null,
                });
                if (!xet.hash.eql(key, Index.key(path, try file.stat(s.io)))) return error.FileChanged;
                break :blk result.id;
            };
            return .{ .key = key, .id = id };
        }

        fn run(d: *Download, items: []Probe, size: u64, bytes: []u8, cut: *const Cut) void {
            var scan = xet.Scan{ .allocator = gpa };
            defer scan.deinit();
            for (items) |*p| p.result = identify(d, p, size, &scan, bytes, cut);
        }
    };

    // Share the scan buffer across files. The last candidate stays on the
    // ordinary path so its handle and chunk nodes can serve as a local base.
    fn identifyBatch(d: *Download, first: *Candidate, size: usize, cut: *const Cut) !bool {
        const s = d.sync;
        const compute = s.budget.compute orelse xet.Compute{ .io = s.io };
        // Avoid many tiny tasks on a small CPU allocation.
        const small = size < 64 << 10;
        const cpus = if (small) std.Thread.getCpuCount() catch xet.Compute.max_lanes else xet.Compute.max_lanes;
        const lanes = @min(compute.lanes, xet.Compute.max_lanes, cpus);
        if (lanes < 2 and (!small or cut.id == null)) return false;
        var items: [small_limit]Probe = undefined;
        const limit = if (small) items.len else @min(batch_limit, @max(lanes, s.buffer.len / size));
        var rest = first;
        var n: usize = 0;
        while (n < limit) : (n += 1) {
            const next = rest.next orelse break;
            items[n] = .{ .path = rest.path };
            rest = next;
        }
        if (n < 4) return false;

        var group: Io.Group = .init;
        const count = @min(n, @max(1, lanes));
        const width = std.mem.alignBackward(usize, s.buffer.len / count, std.atomic.cache_line);
        for (0..count) |i| {
            const part = items[i * n / count .. (i + 1) * n / count];
            const bytes = s.buffer[i * width ..][0..width];
            if (i + 1 == count)
                Probe.run(d, part, size, bytes, cut)
            else
                group.async(compute.io, Probe.run, .{ d, part, size, bytes, cut });
        }
        try group.await(compute.io);

        // Only the owner updates the index and resolves duplicate IDs.
        for (items[0..n]) |p| {
            const hit = p.result catch |err| {
                if (p.smaller != 0) try d.offer(p.path, p.smaller);
                try optional(err);
                continue;
            };
            const id = hit.id orelse {
                // The worker already derived the negative entry's key.
                try s.remember(hit.key, cut.id.?);
                continue;
            };
            if (!s.tree.contains(p.path)) try s.remember(hit.key, id);
            _ = try d.known.getOrPutValue(gpa, id, p.path);
        }
        d.candidates.getPtr(size).?.* = rest;
        return true;
    }

    // Resolve each size bucket once. Never copy a candidate on size alone.
    fn source(d: *Download, id: Hash, size: u64, out: ?*Target) !?Str {
        if (d.known.get(id)) |path| return path;
        const s = d.sync;
        var batch = false;
        var tried = false;
        var cut: Cut = if (out != null) Cut.init(d, id, size) else .{};
        defer cut.group.cancel(s.io);
        while (d.candidates.get(size)) |item| {
            if (batch and try d.identifyBatch(item, @intCast(size), &cut)) {
                if (d.known.get(id)) |path| return path;
                continue;
            }
            if (item.next) |next| d.candidates.getPtr(size).?.* = next else _ = d.candidates.remove(size);
            var smaller: u64 = 0;
            const file = d.openCandidate(item.path, size, if (out != null) &smaller else null) catch |err| {
                if (smaller != 0) try d.offer(item.path, smaller);
                try optional(err);
                continue;
            };
            var keep = false;
            defer if (!keep) file.close(s.io);
            const stat = file.stat(s.io) catch |err| {
                try optional(err);
                continue;
            };
            if (stat.size != size) continue;
            const key = Index.key(item.path, stat);
            const target = if (item.next == null) out else null;
            const cached = try s.cached(key);
            if (cached == null and target == null and try cut.rejects(s, key, file, s.buffer)) {
                try cut.remember(s, key);
                continue;
            }
            batch = cached == null and out != null and size >= probe_min and size <= Sync.rewrite_min;
            // A same-size edit may still contain useful Xorbs. Keep the
            // original handle and its nodes, never publish its ID to CAS.
            const salvage = target != null and target.?.base == null and size >= reuse_min and d.nodes_left != 0;
            const actual = blk: {
                if (cached) |hit| if (!salvage or xet.hash.eql(hit, id)) break :blk hit;
                const scan = s.scanFile(file, size, .{
                    .retain = if (salvage) .{ .nodes = d.nodes_left } else .none,
                }) catch |err| {
                    try optional(err);
                    continue;
                };
                if (xet.hash.eql(scan.id, id)) {
                    if (out) |t| t.copyVerified(s, file, size, item.path, key) catch |err| {
                        if (err == error.WriteFailed) return err;
                        try optional(err);
                        try t.writer.seekTo(0);
                        continue;
                    };
                } else if (scan.data == .nodes) {
                    target.?.base = .{ .file = file, .nodes = try d.keepNodes(scan.data) };
                    keep = true;
                }
                break :blk scan.id;
            };
            if (!s.tree.contains(item.path)) try s.remember(key, actual);
            _ = try d.known.getOrPutValue(gpa, actual, item.path);
            if (xet.hash.eql(id, actual)) return item.path;
            if (item == d.before_hint) {
                batch = false;
                continue;
            }
            if (!tried and cut.id != null and cached == null) {
                tried = true;
                cut.group.concurrent(s.io, Cut.lookup, .{ &cut, d, size }) catch {};
            }
        }
        return null;
    }

    fn find(raw: *anyopaque, id: Hash, size: u64) !?Io.File {
        const d: *Download = @ptrCast(@alignCast(raw));
        const io = d.sync.io;
        try d.mutex.lock(io);
        defer d.mutex.unlock(io);
        if (d.pinned.get(id) orelse d.opened.get(id)) |file| return file;
        if (d.opened.count() + d.pinned.count() >= batch_limit / 2) return null;
        const path = try d.source(id, size, null) orelse return null;
        const file = d.open(path, size) catch |err| {
            try optional(err);
            return null;
        };
        errdefer file.close(io);
        try d.opened.put(gpa, id, file);
        return file;
    }

    fn clearOpened(d: *Download) void {
        var it = d.opened.valueIterator();
        while (it.next()) |file| file.close(d.sync.io);
        d.opened.clearRetainingCapacity();
    }

    // Keep an original alive across an atomic replacement only when a
    // later batch still needs it and no committed copy has taken its place.
    fn replace(d: *Download, want: Want, done: usize) !void {
        const local = want.local orelse return;
        const id = local.id orelse return;
        const path = d.known.get(id) orelse return;
        if (!std.mem.eql(u8, path, want.path)) return;
        _ = d.known.remove(id);
        const last = d.remaining.get(id) orelse return;
        if (last < done or d.pinned.contains(id) or d.pinned.count() >= batch_limit / 2) return;
        const file = d.open(path, d.todo.items[last].file.size) catch |err| return optional(err);
        errdefer file.close(d.sync.io);
        try d.pinned.put(gpa, id, file);
    }

    fn distinct(requests: []const Output) bool {
        for (requests[1..]) |out| if (!xet.hash.eql(out.id, requests[0].id)) return true;
        return false;
    }

    fn connect(d: *Download) !*xet.Client {
        if (d.client == null or d.sync.expiring()) {
            const fresh = try d.sync.connect(false);
            if (d.client) |*client| client.deinit();
            d.client = fresh;
        }
        return &d.client.?;
    }

    fn fetch(d: *Download, requests: []const Output, more: bool) !void {
        // Equal IDs already share a verified stream. Only keep decoded
        // data when a different file can benefit from it.
        if (d.sync.cache and d.cache == null and (more or distinct(requests)))
            d.cache = try xet.Cache.init(gpa, d.sync.io, .{});
        const client = try d.connect();
        if (d.cache) |*cache| client.cache = cache;
        client.files = if (d.candidates.count() != 0 or d.known.count() != 0 or d.pinned.count() != 0)
            .{ .context = d, .find_fn = find }
        else
            null;
        defer d.clearOpened();
        const s = d.sync;
        const jobs: ?usize = if (requests.len == 1) null else if (!s.cache) 8 else if (requests.len > batch_limit) 12 else null;
        try client.downloadManyConcurrent(requests, s.batch_jobs orelse jobs);
    }

    fn needsScratch(d: *const Download) bool {
        return !d.sync.cache and (d.known.count() != 0 or d.pinned.count() != 0);
    }

    // A donor lookup may need the scan buffer. Only lend it to new files.
    fn smallBatch(d: *const Download, todo: []const Want) ?[]const Want {
        if (todo.len < 2 or d.candidates.count() != 0) return null;
        // Keep serial pulls within one ordinary batch.
        const limit: usize = if (d.sync.budget.requests == 1) batch_limit else small_limit;
        var left: u64 = if (d.needsScratch()) stage_bytes / 2 else stage_bytes;
        var n: usize = 0;
        for (todo[0..@min(todo.len, limit)]) |want| {
            const file = want.file;
            if (want.local != null or file.size == 0 or file.size > Sync.small_file or
                d.known.contains(file.id) or d.pinned.contains(file.id)) break;
            // Keep the next request whole when the payload budget runs out.
            if (file.size > left) return if (n < batch_limit) null else todo[0 .. n - n % batch_limit];
            left -= file.size;
            n += 1;
        }
        // Admit a short final batch without splitting an ordinary request group.
        return if (n >= batch_limit or n == todo.len) todo[0..n] else null;
    }

    // Each distinct stream opens its file on first write and closes it on the last.
    const Stage = struct {
        file: *const Hub.File,
        buffer: []u8,
        source: ?*Stage = null,
        view: ?xet.Cache.View = null,
        tmp: *const Staging = undefined,
        name: Str = "",
        group: u16 = 0, // length on the first sibling only
        written: usize = 0,
        pending: ?Io.File = null,
        writer: Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

        fn bytes(f: *const Stage) Str {
            const src = f.source orelse f;
            if (src.view) |view| return view.bytes;
            return src.writer.buffered();
        }

        fn drain(w: *Io.Writer, data: []const Str, splat: usize) Io.Writer.Error!usize {
            const f: *Stage = @alignCast(@fieldParentPtr("writer", w));
            const n = Io.Writer.countSplat(data, splat);
            if (n > f.buffer.len - f.written) return error.WriteFailed;
            const tmp = f.tmp;
            if (f.pending == null) {
                f.pending = tmp.dir.createFile(tmp.io, f.name, .{ .exclusive = true }) catch |err| {
                    if (err == error.Canceled) return error.WriteFailed;
                    w.* = .fixed(f.buffer);
                    return w.writeSplat(data, splat);
                };
            }
            const file = f.pending.?;
            const written = file.writeStreaming(tmp.io, &.{}, data, splat) catch return error.WriteFailed;
            f.written += written;
            if (f.written == f.buffer.len) {
                if (f.file.mtime) |mtime| file.setTimestamps(tmp.io, .{ .modify_timestamp = .{ .new = mtime } }) catch return error.WriteFailed;
                file.close(tmp.io);
                f.pending = null;
            }
            return written;
        }
    };

    const Staging = struct {
        io: Io,
        dir: Io.Dir,
        name: [".buckets-".len + 16]u8,
        files: []Stage,

        fn open(d: *Download, a: std.mem.Allocator, batch: []const Want, files: []Stage) !?*Staging {
            // Existing subdirectories may have different permissions or mounts.
            if (d.sync.cache or d.sync.save_index) return null;
            if (!d.fresh) for (batch) |want| {
                if (Io.Dir.path.dirname(want.path) != null) return null;
            };
            const io = d.sync.io;
            const tmp = try a.create(Staging);
            var id: u64 = undefined;
            io.random(std.mem.asBytes(&id));
            const name = (".buckets-" ++ std.fmt.hex(id)).*;
            const mode = if (@hasDecl(Io.Dir.Permissions, "fromMode")) Io.Dir.Permissions.fromMode(0o700) else Io.Dir.Permissions.default_dir;
            try d.root.createDir(io, &name, mode);
            const dir = d.root.openDir(io, &name, .{ .follow_symlinks = false }) catch |err| {
                d.root.deleteDir(io, &name) catch {};
                return err;
            };
            tmp.* = .{ .io = io, .dir = dir, .name = name, .files = files[0..0] };
            errdefer tmp.close(d.root);

            var first: usize = 0;
            var last: Str = "";
            for (batch, 0..) |want, i| {
                const path = Io.Dir.path.dirname(want.path) orelse "";
                // Keep concurrent writers off the same directory.
                if (i % batch_limit == 0 or !std.mem.eql(u8, path, last)) {
                    first = i;
                    last = path;
                }
                const sub = std.fmt.hex(@as(u16, @intCast(first)));
                const leaf = if (path.len == 0) &std.fmt.hex(@as(u16, @intCast(i))) else Io.Dir.path.basename(want.path);
                const dest = try std.mem.concat(a, u8, &.{ &sub, "/", leaf });
                if (i == first) try dir.createDir(io, &sub, .default_dir);
                files[i].tmp = tmp;
                files[i].name = dest;
                tmp.files.len += 1;
                files[first].group += 1;
            }
            return tmp;
        }

        fn close(tmp: *Staging, root: Io.Dir) void {
            var it = std.mem.reverseIterator(tmp.files);
            while (it.nextPtr()) |f| {
                if (f.pending) |file| file.close(tmp.io);
                if (f.written != 0 or f.pending != null) tmp.dir.deleteFile(tmp.io, f.name) catch {};
                if (f.group != 0) tmp.dir.deleteDir(tmp.io, Io.Dir.path.dirname(f.name).?) catch {};
            }
            tmp.dir.close(tmp.io);
            root.deleteDir(tmp.io, &tmp.name) catch {};
        }

        // Move complete groups in one rename. Merge existing directories file by file.
        fn publishGroup(tmp: *Staging, d: *Download, parent: *Parent, i: usize, path: Str) !usize {
            const first = &tmp.files[i];
            if (first.group == 0) return 0;
            const dest = Io.Dir.path.dirname(path) orelse return 0;
            const group = tmp.files[i..][0..first.group];
            for (group) |f| if (f.written == 0) return 0;
            try parent.select(tmp.io, d.root, dest, true);
            tmp.dir.renamePreserve(Io.Dir.path.dirname(first.name).?, parent.dir, Io.Dir.path.basename(dest), tmp.io) catch |err| {
                try optional(err);
                return 0;
            };
            first.group = 0;
            for (group) |*f| f.written = 0;
            return group.len;
        }
    };

    // Verify the whole batch before publishing any destination.
    fn restoreSmall(d: *Download, batch: []const Want, more: bool) !void {
        const s = d.sync;
        var scratch = std.heap.FixedBufferAllocator.init(s.buffer[stage_bytes..]);
        const a = scratch.allocator();
        const files = try a.alloc(Stage, batch.len);
        var payload: []u8 = s.buffer[0..stage_bytes];
        for (files, batch) |*f, want| {
            const buf = payload[0..@intCast(want.file.size)];
            payload = payload[buf.len..];
            f.* = .{ .file = want.file, .buffer = buf };
        }
        defer for (files) |*f| {
            if (f.view) |*v| v.release();
        };

        const staging = Staging.open(d, a, batch, files) catch |err| blk: {
            try optional(err);
            break :blk null;
        };
        defer if (staging) |tmp| tmp.close(d.root);
        const recover = staging != null and d.needsScratch();
        var ids: xet.hash.Map(*Stage) = .empty;
        try ids.ensureTotalCapacity(a, @intCast(batch.len));
        var outputs = std.ArrayList(Output).initBuffer(try a.alloc(Output, batch.len));
        var reused: u64 = 0;
        for (files) |*f| {
            const file = f.file;
            const entry = ids.getOrPutAssumeCapacity(file.id);
            if (entry.found_existing) {
                // All names publish independently from one verified buffer or cache view.
                const first = entry.value_ptr.*;
                if (first.file.size != file.size) return error.SizeMismatch;
                first.writer = .fixed(first.buffer);
                f.source = first;
                reused += file.size;
                continue;
            }
            entry.value_ptr.* = f;
            if (staging == null) f.writer = .fixed(f.buffer);
            const buf: []u8 = if (recover) payload[0..f.buffer.len] else &.{};
            payload = payload[buf.len..];
            outputs.appendAssumeCapacity(.{
                .id = file.id,
                .size = file.size,
                .writer = &f.writer,
                .view = if (s.cache) &f.view else null,
                .reuse_buffer = buf,
            });
        }
        try d.fetch(outputs.items, more);
        for (files) |*f| {
            const size = if (f.written != 0) f.written else f.bytes().len;
            if (size != f.file.size) return error.SizeMismatch;
        }

        var parent = Parent{ .dir = d.root };
        defer parent.close(s.io);
        var until: usize = 0;
        for (batch, files, 0..) |want, *f, i| {
            if (i < until) continue;
            errdefer std.log.err("cannot restore {f}", .{std.zig.fmtString(want.path)});
            if (staging) |tmp| {
                until = i + try tmp.publishGroup(d, &parent, i, want.path);
                if (i < until) continue;
            }
            try parent.select(s.io, d.root, want.path, true);
            if (f.written != 0) {
                try f.tmp.dir.renamePreserve(f.name, parent.dir, Io.Dir.path.basename(want.path), s.io);
                f.written = 0;
            } else {
                var target: Target = undefined;
                try target.open(s.io, .{ .dir = parent.dir }, want, &.{});
                defer target.close(s.io);
                try target.tmp.file.writeStreamingAll(s.io, f.bytes());
                try target.commit(s, want);
            }
        }
        if (reused != 0) _ = Target.reused(s, reused);
        if (more) for (batch) |want| try d.known.put(gpa, want.file.id, want.path);
    }

    fn restore(d: *Download, batch: []const Want, targets: []Target, buffers: [][8192]u8, remaining: usize) !void {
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
        for (batch, targets, buffers) |want, *target, *buffer| {
            errdefer std.log.err("cannot restore {f}", .{std.zig.fmtString(want.path)});
            const path = Io.Dir.path.dirname(want.path) orelse "";
            const parent: Parent = if (std.mem.eql(u8, path, last))
                .{ .dir = dir }
            else
                try Parent.open(s.io, d.root, want.path, true);
            try target.open(s.io, parent, want, buffer);
            opened += 1;
            dir = parent.dir;
            last = path;
            if (try target.request(d, want)) |output| {
                requests[count] = output;
                count += 1;
            }
        }
        if (count != 0) try d.fetch(requests[0..count], remaining != 0);

        // Check all sizes first. Commits are atomic per file, with no batch rollback.
        for (batch, targets) |want, *target| {
            try target.writer.interface.flush();
            if (target.writer.logicalPos() != want.file.size) return error.SizeMismatch;
        }
        for (batch, targets) |want, *target| {
            if (remaining != 0) try d.replace(want, d.todo.items.len - remaining);
            try target.commit(s, want);
            if (d.pinned.fetchRemove(want.file.id)) |entry| entry.value.close(s.io);
            if (remaining != 0 and want.file.size != 0) try d.known.put(gpa, want.file.id, want.path);
        }
    }
};

const Target = struct {
    parent: Parent,
    tmp: Io.File.Atomic,
    base: ?xet.Download.Base,
    writer: Io.File.Writer,

    fn open(t: *Target, io: Io, parent: Parent, want: Want, buffer: []u8) !void {
        t.base = null;
        t.parent = parent;
        errdefer t.parent.close(io);
        const name = Io.Dir.path.basename(want.path);
        const replace = want.local != null;
        t.tmp = if (!replace and want.file.size <= Sync.small_file)
            try parent.dir.createFileAtomic(io, name, .{})
        else
            try parent.createReadable(io, name, if (replace) Parent.private_file else .default_file);
        t.writer = t.tmp.file.writer(io, buffer);
    }

    fn close(t: *Target, io: Io) void {
        if (t.base) |base| base.file.close(io);
        t.tmp.deinit(io);
        t.parent.close(io);
    }

    // The scan just verified this open file. Check its identity again
    // after the copy so a concurrent edit cannot silently change the result.
    fn copyVerified(t: *Target, s: *Sync, file: Io.File, size: u64, path: Str, key: Hash) !void {
        var reader = file.reader(s.io, &.{});
        reader.interface.streamExact64(&t.writer.interface, size) catch |err| return reader.err orelse err;
        if (!xet.hash.eql(key, Index.key(path, try file.stat(s.io)))) return error.FileChanged;
    }

    // Empty files and verified local copies need no download.
    fn request(t: *Target, d: *Download, want: Want) !?Output {
        const s = d.sync;
        const id = want.file.id;
        const size = want.file.size;
        if (size == 0) {
            if (!xet.hash.eql(id, xet.hash.zero)) return error.InvalidEmptyFile;
            return null;
        }
        const writer = &t.writer.interface;
        if (want.base()) |previous| t.base = .{
            .file = try t.parent.openFile(s.io, want.path),
            .id = previous,
            .nodes = want.local.?.nodes,
        };
        while (true) {
            const pinned = d.pinned.get(id);
            const file = pinned orelse blk: {
                const src = try d.source(id, size, t) orelse break;
                if (t.writer.logicalPos() == size) return reused(s, size);
                break :blk d.open(src, size) catch |err| {
                    try Download.optional(err);
                    _ = d.known.remove(id);
                    continue;
                };
            };
            defer if (pinned == null) file.close(s.io);
            const actual = s.scanFile(file, size, .{ .writer = writer }) catch |err| {
                if (err == error.WriteFailed) return err;
                try Download.optional(err);
                try t.writer.seekTo(0);
                break;
            };
            if (xet.hash.eql(actual.id, id)) return reused(s, size);
            if (d.pinned.fetchRemove(id)) |entry| entry.value.close(s.io);
            _ = d.known.remove(id);
            try t.writer.seekTo(0);
        }
        return .{ .id = id, .size = size, .writer = writer, .base = t.base };
    }

    fn reused(s: *Sync, size: u64) ?Output {
        if (s.progress) |p| _ = p.stats.reused.fetchAdd(size, .monotonic);
        return null;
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

test "small staging streams fragments and preserves existing files" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = Hub.File{ .size = 3, .id = xet.hash.zero, .mtime = null };
    var buf: [3]u8 = @splat(0);
    const staging = Download.Staging{ .io = io, .dir = tmp.dir, .name = undefined, .files = &.{} };
    const slot = Download.Stage{ .tmp = &staging, .name = "abc", .file = &file, .buffer = &buf };
    var whole = slot;
    try whole.writer.writeAll("abc");
    try t.expectEqual(3, whole.written);
    try t.expect(whole.pending == null);
    try t.expectEqualStrings("\x00\x00\x00", &buf);
    try t.expectError(error.WriteFailed, whole.writer.writeAll("d"));
    var parts = slot;
    parts.name = "parts";
    try parts.writer.writeAll("a");
    try t.expect(parts.pending != null);
    try parts.writer.writeAll("bc");
    try t.expect(parts.pending == null);
    try t.expectEqualStrings("\x00\x00\x00", &buf);
    try t.expectEqualStrings("abc", try tmp.dir.readFile(io, parts.name, &buf));

    var collision = slot;
    try collision.writer.writeAll("xyz");
    try t.expectEqualStrings("xyz", collision.writer.buffered());
    try t.expectEqualStrings("abc", try tmp.dir.readFile(io, slot.name, &buf));
}

test "large pull targets support readback before atomic commit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = Hub.File{ .size = 160 << 20, .id = xet.hash.zero, .mtime = null };
    for ([_]?Local{ null, .{ .key = xet.hash.zero } }) |local| {
        const want = Want{ .path = "model", .file = &file, .local = local };
        var target: Target = undefined;
        try target.open(io, .{ .dir = tmp.dir }, want, &.{});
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

test "small pulls respect the scratch budget and stop before local reuse" {
    const t = std.testing;
    var file = Hub.File{ .size = 4096, .id = xet.hash.data("new"), .mtime = null };
    var todo: [small_limit + 1]Want = @splat(.{ .path = "a", .file = &file, .local = null });
    var s: Sync = undefined;
    s.budget = .{ .requests = 16 };
    s.cache = false;
    var d = Download{ .sync = &s, .root = undefined };
    defer d.known.deinit(gpa);
    defer d.candidates.deinit(gpa);
    const expect = t.expectEqual;
    try t.expect(d.smallBatch(todo[0..1]) == null);
    for ([_]usize{ 2, 48, 95, 96 }) |n| try expect(n, d.smallBatch(todo[0..n]).?.len);
    try expect(small_limit, d.smallBatch(&todo).?.len);
    s.budget.requests = 1;
    try expect(batch_limit, d.smallBatch(&todo).?.len);
    s.budget.requests = 16;
    file.size = stage_bytes / 48;
    try expect(48, d.smallBatch(todo[0..48]).?.len);
    try t.expect(d.smallBatch(todo[0..49]) == null);
    file.size = stage_bytes / 128;
    try expect(128, d.smallBatch(todo[0..128]).?.len);
    try expect(batch_limit, d.smallBatch(&todo).?.len);
    try d.known.put(gpa, xet.hash.data("donor"), "donor");
    try expect(64, d.smallBatch(todo[0..64]).?.len);
    try t.expect(d.smallBatch(todo[0..65]) == null);
    s.cache = true;
    try expect(128, d.smallBatch(todo[0..128]).?.len);
    s.cache = false;
    d.known.clearRetainingCapacity();
    file.size = std.math.maxInt(u64);
    try t.expect(d.smallBatch(&todo) == null);
    file.size = 4096;
    todo[120].local = .{ .key = file.id };
    try expect(120, d.smallBatch(&todo).?.len);
    try d.known.put(gpa, file.id, "existing");
    try t.expect(d.smallBatch(&todo) == null);
    d.known.clearRetainingCapacity();
    var donor = Download.Candidate{ .path = "donor", .next = null };
    try d.candidates.put(gpa, file.size, &donor);
    try t.expect(d.smallBatch(&todo) == null);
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

test "pull finds a nested rename and preserves originals across batches without a CAS" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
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
    defer sync.scan.deinit();
    try tmp.dir.createDirPath(io, "extra");
    try tmp.dir.writeFile(io, .{ .sub_path = "extra/other", .data = "rename" });
    const id = try xet.hash.file(a, &.{.{ .hash = xet.hash.data("rename"), .size = 6 }});
    try sync.tree.put(a, "new", .{ .id = id, .size = 6, .mtime = null });
    const n = batch_limit + 1;
    for (0..n) |i| {
        const path = try std.fmt.allocPrint(a, "{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = &.{@intCast(i)} });
        const next = xet.hash.data(&.{@intCast((i + 1) % n)});
        const wanted = try xet.hash.file(a, &.{.{ .hash = next, .size = 1 }});
        try sync.tree.put(a, path, .{ .id = wanted, .size = 1, .mtime = null });
    }
    try run(&sync, tmp.dir);
    var buf: [16]u8 = undefined;
    for ([_]Str{ "extra/other", "new" }) |path|
        try t.expectEqualStrings("rename", try tmp.dir.readFile(io, path, &buf));
    for (sync.tree.keys()[1..], 0..) |path, i|
        try t.expectEqualSlices(u8, &.{@intCast((i + 1) % n)}, try tmp.dir.readFile(io, path, &buf));
}

test "a cold search skips vanished donors, verifies a batch hit and keeps the last base" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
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
        .save_index = true,
        .dry = false,
        .cache = true,
        .checksum = false,
    };
    defer sync.scan.deinit();
    var d = Download{ .sync = &sync, .root = tmp.dir };
    defer d.deinit();
    const data = try a.alloc(u8, reuse_min);
    @memset(data, 0);
    for ([_]Str{ "base", "a", "b", "c", "gone", "first" }, 0..) |name, i| {
        data[0] = @intCast(i);
        if (!std.mem.eql(u8, name, "gone"))
            try tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
        try d.offer(name, data.len);
    }
    const file = try tmp.dir.openFile(io, "b", .{});
    defer file.close(io);
    const id = (try sync.scanFile(file, data.len, .{})).id;
    const want = Want{ .path = "out", .file = &.{ .id = id, .size = data.len, .mtime = null }, .local = null };
    var target: Target = undefined;
    try target.open(io, .{ .dir = tmp.dir }, want, &.{});
    defer target.close(io);
    try t.expect(try target.request(&d, want) == null);
    try t.expectEqual(data.len, target.writer.logicalPos());
    try t.expectEqualStrings("b", d.known.get(id).?);
    try t.expectEqualStrings("base", d.candidates.get(data.len).?.path);
    try t.expectEqual(4, index.records.items.len);
}

test "the donor filter accepts every interior Xet cut and ignores EOF" {
    const t = std.testing;
    const Cut = Download.Cut;
    const data = try t.allocator.alloc(u8, 4 << 20);
    defer t.allocator.free(data);
    var random = std.Random.DefaultPrng.init(42);
    random.random().bytes(data);
    @memset(data[0 .. 2 * Cut.max], 0);
    const chunks = try xet.chunker.chunkBuffer(t.allocator, data);
    defer t.allocator.free(chunks);
    var begin: usize = 0;
    var natural: usize = 0;
    var forced: usize = 0;
    for (chunks) |chunk| {
        var cut: Cut = .{};
        cut.publish(t.io, data.len, begin, chunk.data.len);
        begin += chunk.data.len;
        try t.expectEqual(begin != data.len, cut.ready.isSet());
        if (!cut.ready.isSet()) continue;
        if (chunk.data.len == Cut.max) forced += 1 else natural += 1;
        const start: usize = @intCast(cut.offset);
        try t.expectEqual(begin, start + cut.len);
        try t.expect(xet.chunker.isCompleteChunk(data[start..begin]));
    }
    try t.expect(forced != 0 and natural != 0);
}

test "one chunk rejects different candidates and keeps a possible donor" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "candidate", .{ .read = true });
    defer file.close(io);
    const bytes = try t.allocator.alloc(u8, 32 << 10);
    defer t.allocator.free(bytes);
    @memset(bytes, 0);
    try file.writePositionalAll(io, bytes, 0);
    var scan = xet.Scan{ .allocator = t.allocator };
    defer scan.deinit();
    const result = try scan.file(io, file, bytes.len, bytes, .{ .retain = .chunks });
    try t.expectEqual(1, result.data.chunks.len);
    var cut = Download.Cut{ .id = result.id };
    cut.publish(io, bytes.len, 0, bytes.len);
    try t.expect(cut.ready.isSet());
    var index: Index = .{};
    var sync: Sync = undefined;
    sync.io = io;
    sync.index = &index;
    try t.expect(!try cut.rejects(&sync, xet.hash.zero, file, bytes));
    try file.writePositionalAll(io, "x", bytes.len - 1);
    try t.expect(try cut.rejects(&sync, xet.hash.zero, file, bytes));
    cut.leaf = result.data.chunks[0].hash;
    try t.expect(try cut.rejects(&sync, xet.hash.zero, file, bytes));
    try file.writePositionalAll(io, "\x00", bytes.len - 1);
    try t.expect(!try cut.rejects(&sync, xet.hash.zero, file, bytes));
}
