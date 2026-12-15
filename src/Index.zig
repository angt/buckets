const Index = @This();
const std = @import("std");
const Io = std.Io;
const xet = @import("xet");
const Parent = @import("Parent.zig");
const Hash = xet.Hash;
// On disk, a digest precedes a sequence of 64-byte records.
const Record = extern struct { local: Hash, id: Hash };

// The table stores row numbers. Hash and compare the local IDs they refer to.
const Rows = struct {
    items: []const Record = &.{},

    pub fn hash(_: Rows, local: Hash) u64 {
        return xet.hash.truncated(local);
    }

    pub fn eql(rows: Rows, local: Hash, i: u32) bool {
        return xet.hash.eql(local, rows.items[i].local);
    }
};

// Reserve while empty and use *Adapted with Rows. Growing later would hash row numbers.
const Table = std.AutoHashMapUnmanaged(u32, void);

dir: ?Io.Dir = null,
name: [64]u8 = undefined,
rows: Rows = .{},
old: Table = .empty,
digest: ?Hash = null,
records: std.ArrayList(Record) = .empty,

pub fn open(io: Io, arena: std.mem.Allocator, home: []const u8, root: Io.Dir) !Index {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = buf[0..try root.realPath(io, &buf)];
    const base = try Io.Dir.path.join(arena, &.{ home, ".buckets", "cache" });
    const dir = try Io.Dir.cwd().createDirPathOpen(io, base, .{
        .open_options = .{ .follow_symlinks = false },
    });
    return .{ .dir = dir, .name = xet.hash.toHex(xet.hash.data(path)) };
}

fn exists(index: *const Index, io: Io) !bool {
    const stat = index.dir.?.statFile(io, &index.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .file) return error.UnsafeDestination;
    return true;
}

pub fn read(index: *Index, io: Io, arena: std.mem.Allocator) !void {
    std.debug.assert(index.old.count() == 0 and index.rows.items.len == 0 and index.digest == null);
    // Opening a FIFO for reading could block before we can stat the handle.
    if (!try index.exists(io)) return;
    const file = index.dir.?.openFile(io, &index.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.UnsafeDestination;
    var digest: Hash = undefined;
    if (stat.size <= digest.len or stat.size > 256 << 20) return;
    const len: usize = @intCast(stat.size - digest.len);
    if (len % @sizeOf(Record) != 0) return;
    if (try file.readPositionalAll(io, &digest, 0) != digest.len) return;

    const count = len / @sizeOf(Record);
    const records = try arena.alloc(Record, count);
    errdefer arena.free(records);
    const bytes = std.mem.sliceAsBytes(records);
    if (try file.readPositionalAll(io, bytes, digest.len) != len) return arena.free(records);

    // Check large indexes in parallel. Publish the table only after verification.
    const rows: Rows = .{ .items = records };
    var table: Table = .empty;
    try table.ensureTotalCapacity(arena, @intCast(count));
    var check = if (len >= 1 << 20) io.async(xet.hash.data, .{bytes}) else null;
    for (records, 0..) |*row, i| {
        const slot = table.getOrPutAssumeCapacityAdapted(row.local, rows);
        slot.key_ptr.* = @intCast(i);
    }
    const actual = if (check) |*task| task.await(io) else xet.hash.data(bytes);
    if (!xet.hash.eql(digest, actual)) {
        table.deinit(arena);
        return arena.free(records);
    }
    index.rows = rows;
    index.old = table;
    if (!@hasDecl(Io.File.Permissions, "toMode") or stat.permissions.toMode() & 0o077 == 0)
        index.digest = digest;
}

pub fn get(index: *const Index, local: Hash) ?Hash {
    const i = index.old.getKeyAdapted(local, index.rows) orelse return null;
    return index.rows.items[i].id;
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
    const present = try index.exists(io);
    if (rows.len == 0) {
        if (present) dir.deleteFile(io, &index.name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    }
    var tmp = try dir.createFileAtomic(io, &index.name, .{
        .replace = true,
        .permissions = Parent.private_file,
    });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, &digest);
    try tmp.file.writeStreamingAll(io, rows);
    try tmp.replace(io);
}

test "index records keep the original pair of hashes on disk" {
    const local: Hash = @splat(1);
    const id: Hash = @splat(2);
    const legacy = [_]Hash{ local, id };
    const row: Record = .{ .local = local, .id = id };
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&legacy), std.mem.asBytes(&row));
}

test "lookups use the whole local hash and only verified rows" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const empty: Index = .{ .dir = tmp.dir, .name = @splat('a') };
    var index = empty;
    defer index.records.deinit(a);
    try index.save(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, &index.name, .{}));

    // All ten keys have the same truncated hash.
    for (1..11) |i| {
        var local = xet.hash.zero;
        local[31] = @intCast(i);
        try index.remember(a, local, @splat(@intCast(i)));
        if (i == 5) try index.remember(a, index.records.items[0].local, @splat(42));
    }
    try index.save(io);
    try std.testing.checkAllAllocationFailures(a, checkLookups, .{empty});

    // Exercise both outcomes of parallel verification with the same ten keys.
    const last = index.records.items[index.records.items.len - 1];
    @memset(try index.records.addManyAsSlice(a, (1 << 20) / @sizeOf(Record)), last);
    try index.save(io);
    try checkLookups(a, empty);

    {
        const file = try tmp.dir.openFile(io, &index.name, .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, &xet.hash.zero, 0);
    }
    var damaged = empty;
    defer a.free(damaged.rows.items);
    defer damaged.old.deinit(a);
    try damaged.read(io, a);
    try std.testing.expectEqual(0, damaged.old.count());
    try std.testing.expectEqual(0, damaged.rows.items.len);
    try damaged.save(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, &index.name, .{}));
}

fn checkLookups(a: std.mem.Allocator, empty: Index) !void {
    var loaded = empty;
    defer a.free(loaded.rows.items);
    defer loaded.old.deinit(a);
    try loaded.read(std.testing.io, a);
    try std.testing.expect(loaded.old.capacity() >= 10);
    try std.testing.expectEqual(10, loaded.old.count());
    for (1..11) |i| {
        var local = xet.hash.zero;
        local[31] = @intCast(i);
        const expected: Hash = @splat(if (i == 1) 42 else @intCast(i));
        try std.testing.expectEqual(expected, loaded.get(local).?);
    }
    try std.testing.expect(loaded.get(xet.hash.zero) == null);
}
