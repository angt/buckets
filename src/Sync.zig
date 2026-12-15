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
buffer: []u8,
index: *Index,
load_index: bool,
save_index: bool,
dry: bool,
cache: bool,
checksum: bool,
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

pub fn skipByTime(s: *Sync, path: Str, local: Io.File.Stat, remote: *const Hub.File) !bool {
    if (s.checksum or local.size != remote.size) return false;
    const time = remote.mtime orelse return false;
    // The Hub stores modification times in milliseconds.
    if (@abs(local.mtime.nanoseconds - time.nanoseconds) >= std.time.ns_per_ms) return false;
    // A time match alone cannot establish the local content ID.
    if (s.save_index and (s.load_index or s.index.old.count() != 0)) {
        const key = Index.key(path, local);
        if (try s.cached(key)) |id| try s.remember(key, id);
    }
    return true;
}

pub const Capture = union(enum) {
    none,
    // Chunks borrow the buffer only when it holds the entire file.
    chunks: *std.ArrayList(xet.chunker.Chunk),
    nodes: *std.ArrayList(xet.hash.Node),
};

pub const max_nodes = 128 * 1024;

fn record(tree: *xet.hash.Aggregator, capture: Capture, chunk: xet.chunker.Chunk) !void {
    const node: xet.hash.Node = .{ .hash = chunk.hash, .size = chunk.data.len };
    try tree.add(node);
    switch (capture) {
        .none => {},
        .chunks => |list| try list.append(gpa, chunk),
        .nodes => |list| if (list.items.len < max_nodes) try list.append(gpa, node),
    }
}

pub fn hashFile(
    s: *Sync,
    file: Io.File,
    size: u64,
    copy: ?*Io.Writer,
    capture: Capture,
) !Hash {
    var chunker: xet.chunker.Chunker = .init();
    defer chunker.deinit(gpa);
    var tree: xet.hash.Aggregator = .{};

    // Keep single-buffer files intact for borrowed chunks. Otherwise read ahead
    // into the other half while hashing this one.
    const block = if (size <= s.buffer.len) s.buffer.len else s.buffer.len / 2;
    var part = s.buffer[0..@min(size, block)];
    var spare = s.buffer[block..];
    if (try file.readPositionalAll(s.io, part, 0) != part.len) return error.FileChanged;

    var offset: u64 = 0;
    while (part.len != 0) {
        offset += part.len;
        const next = spare[0..@min(size - offset, spare.len)];
        var read = if (next.len != 0) s.io.async(Io.File.readPositionalAll, .{ file, s.io, next, offset }) else null;
        errdefer if (read) |*job| {
            _ = job.cancel(s.io) catch {};
        };

        if (copy) |writer| try writer.writeAll(part);
        var it: xet.chunker.Iterator = .{ .io = s.io, .input = part, .final = offset == size };
        while (try it.next(&chunker, gpa)) |chunk|
            try record(&tree, capture, chunk);

        if (read) |*job| {
            if (try job.await(s.io) != next.len) return error.FileChanged;
        }
        spare = part;
        part = next;
    }
    if ((try chunker.finish(gpa)).chunk) |chunk|
        try record(&tree, capture, chunk);
    return tree.fileHash();
}

pub fn expiring(s: *Sync) bool {
    return Io.Timestamp.now(s.io, .real).toSeconds() + 30 >= s.hub.expires;
}
