const Index = @This();
const std = @import("std");
const Io = std.Io;
const xet = @import("xet");
const Parent = @import("Parent.zig");
const Hash = xet.Hash;
// On disk, a digest precedes a sequence of 64-byte records.
const Record = extern struct { local: Hash, id: Hash };

dir: ?Io.Dir = null,
name: [64]u8 = undefined,
old: xet.hash.Map(Hash) = .empty,
digest: ?Hash = null,
records: std.ArrayList(Record) = .empty,

pub fn open(io: Io, arena: std.mem.Allocator, home: []const u8, root: Io.Dir, load: bool) !Index {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = buf[0..try root.realPath(io, &buf)];
    const base = try Io.Dir.path.join(arena, &.{ home, ".buckets", "cache" });
    const dir = try Io.Dir.cwd().createDirPathOpen(io, base, .{
        .open_options = .{ .follow_symlinks = false },
    });
    errdefer dir.close(io);
    var index: Index = .{ .dir = dir, .name = xet.hash.toHex(xet.hash.data(path)) };
    if (load) try index.read(io, arena);
    return index;
}

fn read(index: *Index, io: Io, arena: std.mem.Allocator) !void {
    const dir = index.dir.?;
    const gpa = std.heap.smp_allocator;
    const data = dir.readFileAlloc(io, &index.name, gpa, .limited(256 << 20)) catch return;
    defer gpa.free(data);
    const header = @sizeOf(Hash);
    if (data.len < header) return;
    const rows = data[header..];
    if (rows.len % @sizeOf(Record) != 0) return;
    const digest = data[0..header].*;
    if (!xet.hash.eql(digest, xet.hash.data(rows))) return;
    index.digest = digest;
    const records = std.mem.bytesAsSlice(Record, rows);
    try index.old.ensureTotalCapacity(arena, @intCast(records.len));
    for (records) |row| index.old.putAssumeCapacity(row.local, row.id);
}

pub fn remember(index: *Index, arena: std.mem.Allocator, local: Hash, id: Hash) !void {
    if (index.records.items.len == 0)
        try index.records.ensureTotalCapacityPrecise(arena, index.old.count());
    try index.records.append(arena, .{ .local = local, .id = id });
}

pub fn key(path: []const u8, stat: Io.File.Stat) Hash {
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update(&std.mem.toBytes(stat.inode));
    hash.update(&std.mem.toBytes(stat.size));
    hash.update(&@as([12]u8, @bitCast(stat.mtime.nanoseconds)));
    hash.update(&@as([12]u8, @bitCast(stat.ctime.nanoseconds)));
    hash.update(path);
    var digest: Hash = undefined;
    hash.final(&digest);
    return digest;
}

pub fn save(index: *Index, io: Io) !void {
    const dir = index.dir orelse return;
    const rows = std.mem.sliceAsBytes(index.records.items);
    const digest = xet.hash.data(rows);
    if (index.digest) |old| if (xet.hash.eql(old, digest)) return;
    const previous = dir.statFile(io, &index.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var tmp = try dir.createFileAtomic(io, &index.name, .{
        .replace = true,
        .permissions = if (previous != null) Parent.private_file else .default_file,
    });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, &digest);
    try tmp.file.writeStreamingAll(io, rows);
    try Parent.replace(io, &tmp, previous);
}

test "index records keep the original pair of hashes on disk" {
    const local: Hash = @splat(1);
    const id: Hash = @splat(2);
    const legacy = [_]Hash{ local, id };
    const row: Record = .{ .local = local, .id = id };
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&legacy), std.mem.asBytes(&row));
}
