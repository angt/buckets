const Sync = @This();
const std = @import("std");
const Io = std.Io;
const xet = @import("xet");
const Hub = @import("Hub.zig");
const Index = @import("Index.zig");
const Str = []const u8;
const Hash = xet.Hash;
const gpa = std.heap.smp_allocator;

io: Io,
arena: std.mem.Allocator,
hub: *Hub,
tree: Hub.Tree,
jobs: ?usize = null,
buffer: *Buffer,
index: *Index,
load_index: bool,
save_index: bool,
dry: bool,
cache: bool,
checksum: bool,
progress: ?*@import("Progress.zig") = null,
changed: usize = 0,
same: usize = 0,
bytes: u64 = 0,

pub fn change(s: *Sync, path: Str, size: u64) void {
    s.changed += 1;
    s.bytes += size;
    if (s.dry) std.debug.print("  {f}\n", .{std.zig.fmtString(path)});
}

pub fn cached(s: *Sync, key: Hash) !?Hash {
    if (s.load_index) {
        s.load_index = false;
        s.index.read(s.io, s.arena) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            std.log.warn("cannot read cache ({s})", .{@errorName(err)});
            s.save_index = false;
        };
    }
    return s.index.get(key);
}

pub fn remember(s: *Sync, key: Hash, id: Hash) !void {
    if (s.save_index) try s.index.remember(s.arena, key, id);
}

// Holds a full Xet read buffer or a batch of borrowed small-file chunks.
pub const Buffer = [8 << 20]u8;
pub const small_file = 2 << 20;
pub const rewrite_min = 64 << 20;

// A prefix can rule out equality. Never use it to identify a local file.
pub fn prefixKey(id: Hash) Hash {
    return xet.hash.keyed(id, "buckets prefix");
}

pub fn rememberPrefix(s: *Sync, id: Hash, prefix: ?Hash) !void {
    if (!s.save_index) return;
    const key = prefixKey(id);
    const value = prefix orelse s.index.get(key) orelse return;
    try s.remember(key, value);
}

pub fn skipByTime(s: *Sync, path: Str, local: Io.File.Stat, remote: *const Hub.File) !bool {
    if (s.checksum or local.size != remote.size) return false;
    const time = remote.mtime orelse return false;
    // The Hub stores modification times in milliseconds.
    if (@abs(local.mtime.nanoseconds - time.nanoseconds) >= std.time.ns_per_ms) return false;
    // A time match alone cannot establish the local content ID.
    if (s.save_index and (s.load_index or s.index.old.count() != 0)) {
        const key = Index.key(path, local);
        const id = try s.cached(key);
        // The next push compares the prefix against the remote version.
        if (local.size > rewrite_min) try s.rememberPrefix(remote.id, null);
        if (id) |known| try s.remember(key, known);
    }
    return true;
}

const Output = union(enum) {
    discard,
    copy: *Io.Writer,
    // Chunks borrow the buffer only when it holds the entire file.
    chunks: *std.ArrayList(xet.chunker.Chunk),
    nodes: *std.ArrayList(xet.hash.Node),
};

pub const max_nodes = 128 * 1024;

fn record(tree: *xet.hash.Aggregator, output: Output, chunk: xet.chunker.Chunk) !void {
    const node: xet.hash.Node = .{ .hash = chunk.hash, .size = chunk.data.len };
    try tree.add(node);
    switch (output) {
        .discard, .copy => {},
        .chunks => |list| try list.append(gpa, chunk),
        // Keep one extra node to distinguish an exact fit from a truncated scan.
        .nodes => |list| if (list.items.len <= max_nodes) try list.append(gpa, node),
    }
}

pub fn hashFile(s: *Sync, file: Io.File, size: u64, output: Output) !Hash {
    std.debug.assert(output != .chunks or size <= small_file);
    var chunker: xet.chunker.Chunker = .init();
    defer chunker.deinit(gpa);
    var tree: xet.hash.Aggregator = .{};

    // Keep single-buffer files intact for borrowed chunks. Otherwise read ahead
    // into the other half while hashing this one.
    const buffer: []u8 = if (size <= rewrite_min) s.buffer[0..small_file] else s.buffer;
    const block = if (size <= buffer.len) buffer.len else buffer.len / 2;
    var part = buffer[0..@min(size, block)];
    var spare = buffer[block..];
    if (try file.readPositionalAll(s.io, part, 0) != part.len) return error.FileChanged;

    var offset: u64 = 0;
    while (part.len != 0) {
        offset += part.len;
        const next = spare[0..@min(size - offset, spare.len)];
        var read = if (next.len != 0) s.io.async(Io.File.readPositionalAll, .{ file, s.io, next, offset }) else null;
        errdefer if (read) |*job| {
            _ = job.cancel(s.io) catch {};
        };

        if (output == .copy) try output.copy.writeAll(part);
        var it: xet.chunker.Iterator = .{ .io = s.io, .input = part, .final = offset == size };
        while (try it.next(&chunker, gpa)) |chunk|
            try record(&tree, output, chunk);
        if (output == .discard) if (s.progress) |p| p.scanned(part.len);

        if (read) |*job| {
            if (try job.await(s.io) != next.len) return error.FileChanged;
        }
        spare = part;
        part = next;
    }
    if ((try chunker.finish(gpa)).chunk) |chunk|
        try record(&tree, output, chunk);
    return tree.fileHash();
}

pub fn expiring(s: *Sync) bool {
    return Io.Timestamp.now(s.io, .real).toSeconds() + 30 >= s.hub.expires;
}

test "a time match keeps the remote prefix and the verified local ID" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stat = try tmp.dir.stat(io);
    stat.size = rewrite_min + 1;
    const remote: Hub.File = .{ .id = @splat(1), .size = stat.size, .mtime = stat.mtime };
    const local: Hash = @splat(2);
    const head: Hash = @splat(3);
    const key = Index.key("a", stat);
    const empty: Index = .{ .dir = tmp.dir, .name = @splat('z') };
    var index = empty;
    try index.remember(a, key, local);
    try index.remember(a, prefixKey(remote.id), head);
    try index.save(io);

    index = empty;
    var s: Sync = undefined;
    s.io = io;
    s.arena = a;
    s.index = &index;
    s.load_index = true;
    s.save_index = true;
    s.checksum = false;
    try std.testing.expect(try s.skipByTime("a", stat, &remote));
    try index.save(io);
    index = empty;
    try index.read(io, a);
    try std.testing.expectEqual(local, index.get(key).?);
    try std.testing.expectEqual(head, index.get(prefixKey(remote.id)) orelse return error.MissingPrefix);
}

test "an indexed scan distinguishes an exact fit from overflow" {
    var nodes: std.ArrayList(xet.hash.Node) = .empty;
    defer nodes.deinit(gpa);
    try nodes.ensureTotalCapacity(gpa, max_nodes + 1);
    try nodes.resize(gpa, max_nodes - 1);

    var tree: xet.hash.Aggregator = .{};
    const chunk: xet.chunker.Chunk = .{ .data = "x", .hash = xet.hash.data("x") };
    for ([_]usize{ max_nodes, max_nodes + 1, max_nodes + 1 }) |expected| {
        try record(&tree, .{ .nodes = &nodes }, chunk);
        try std.testing.expectEqual(expected, nodes.items.len);
    }
}
