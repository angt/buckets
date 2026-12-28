const Hub = @This();
const parse = @import("parse.zig");
const Paths = @import("Paths.zig");
const std = @import("std");
const xet = @import("xet");
const mem = std.mem;
const Allocator = mem.Allocator;
const Str = []const u8;

http: std.http.Client,
origin: Str,
bearer: ?Str,
base: Str = "",
expires: i64 = 0,
creating: ?std.Io.Future(anyerror!void) = null,

pub const File = struct {
    id: xet.Hash,
    size: u64,
    mtime: ?std.Io.Timestamp,
};
pub const Tree = std.StringArrayHashMapUnmanaged(File);

pub fn select(h: *Hub, arena: Allocator, owner: ?Str, name: Str) !Str {
    const user = owner orelse blk: {
        if (h.bearer == null) return error.TokenRequired;
        const me = try h.request(arena, "/api/whoami-v2", .get);
        const info = try json(struct { name: Str }, arena, me.body);
        break :blk info.name;
    };
    if (!validName(user) or !validName(name)) return error.InvalidBucket;
    const id = try std.fmt.allocPrint(arena, "{s}/{s}", .{ user, name });
    h.base = try mem.concat(arena, u8, &.{ "/api/buckets/", id });
    return id;
}

pub fn validName(s: Str) bool {
    if (s.len == 0 or s.len > 96 or s[0] == '.' or s[s.len - 1] == '.') return false;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    }
    return mem.find(u8, s, "..") == null;
}

const Entry = struct {
    type: Str,
    path: Str,
    size: ?u64 = null,
    xetHash: ?Str = null,
    mode: ?u32 = null,
    mtime: ?Str = null,

    fn insert(entry: Entry, arena: Allocator, files: *Tree, filter: ?*Paths) !void {
        if (mem.eql(u8, entry.type, "directory")) return;
        if (!mem.eql(u8, entry.type, "file")) return error.UnknownEntry;
        if (entry.mode) |mode| if (mode & 0o170000 == 0o120000) return error.RemoteSymlink;
        try Paths.check(entry.path);
        if (filter) |paths| if (!paths.matches(entry.path)) return;

        const hex = entry.xetHash orelse return error.MissingHash;
        const path = try arena.dupe(u8, entry.path);
        const slot = try files.getOrPut(arena, path);
        if (slot.found_existing) return error.DuplicatePath;
        slot.value_ptr.* = .{
            .id = try xet.hash.fromHex(hex),
            .size = entry.size orelse return error.MissingSize,
            .mtime = if (entry.mtime) |time| parse.timestamp(time) else null,
        };
    }
};

pub fn list(h: *Hub, arena: Allocator, filter: ?*Paths) !Tree {
    const prefix = try mem.concat(arena, u8, &.{ h.base, "/tree?" });
    var page: Str = try mem.concat(arena, u8, &.{ prefix, "recursive=true" });
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var files: Tree = .empty;
    while (true) {
        const visit = try seen.getOrPut(arena, page);
        if (visit.found_existing) return error.InvalidNextPage;
        var scratch = std.heap.ArenaAllocator.init(h.http.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const response = h.request(a, page, .tree) catch |err| {
            // Only a missing first page can mean the bucket needs creating.
            if (err == error.BucketNotFound and seen.count() > 1) return error.PageNotFound;
            return err;
        };
        const entries = try json([]const Entry, a, response.body);
        if (filter == null) try files.ensureUnusedCapacity(arena, entries.len);
        for (entries) |entry| try entry.insert(arena, &files, filter);
        const url = response.next orelse break;
        const path = mem.cutPrefix(u8, url, h.origin) orelse url;
        if (!mem.startsWith(u8, path, prefix)) return error.InvalidNextPage;
        page = try arena.dupe(u8, path);
    }
    for (files.keys()) |path| {
        for (path, 0..) |c, i| {
            if (c == '/' and files.contains(path[0..i])) return error.PathConflict;
        }
    }
    if (filter) |paths| try paths.checkMatches();
    return files;
}

pub fn startCreate(h: *Hub, id: Str) void {
    h.creating = h.http.io.async(create, .{ h, id });
}

fn create(h: *Hub, id: Str) anyerror!void {
    var scratch = std.heap.ArenaAllocator.init(h.http.allocator);
    defer scratch.deinit();
    var body = "{\"visibility\":\"private\"}".*;
    _ = try h.request(scratch.allocator(), h.base, .{ .create = &body });
    @import("Progress.zig").print("created private bucket {s}\n", .{id});
}

pub fn waitCreated(h: *Hub) !void {
    if (h.creating) |*task| {
        defer h.creating = null;
        try task.await(h.http.io);
    }
}

pub fn connect(h: *Hub, push: bool) !xet.Client {
    var scratch = std.heap.ArenaAllocator.init(h.http.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const endpoint = if (push) "/xet-write-token" else "/xet-read-token";
    const path = try mem.concat(a, u8, &.{ h.base, endpoint });
    const response = try h.request(a, path, .get);
    const token = try json(struct { casUrl: Str, accessToken: Str, exp: i64 }, a, response.body);
    if (!trusted(token.casUrl) or mem.findAny(u8, token.accessToken, "\r\n") != null)
        return error.InvalidCredentials;
    h.expires = token.exp;
    return xet.Client.init(h.http.allocator, h.http.io, token.casUrl, token.accessToken);
}

// Encode each path while the scan buffer is still alive. Only the NDJSON survives a scan.
pub const Batch = struct {
    body: std.Io.Writer.Allocating = .init(std.heap.smp_allocator),
    count: usize = 0,
    pending: ?struct {
        req: std.http.Client.Request,
        scratch: std.heap.ArenaAllocator,
        path: Str,
        count: usize,
    } = null,

    pub fn deinit(batch: *Batch) void {
        batch.wait() catch {};
        batch.body.deinit();
    }

    pub fn add(batch: *Batch, path: Str, id: xet.Hash, mtime: i64) !void {
        const hex = xet.hash.toHex(id);
        const writer = &batch.body.writer;
        try std.json.Stringify.value(.{
            .type = "addFile",
            .path = path,
            .xetHash = @as(Str, &hex),
            .mtime = mtime,
        }, .{}, writer);
        try writer.writeByte('\n');
        batch.count += 1;
    }

    // The full request body is flushed before reusing its buffer. Only the
    // response needs to wait while the next batch is packed.
    pub fn publish(batch: *Batch, hub: *Hub) !void {
        std.debug.assert(batch.pending == null);
        if (batch.count == 0) return;
        var scratch = std.heap.ArenaAllocator.init(hub.http.allocator);
        errdefer scratch.deinit();
        const a = scratch.allocator();
        const path = try mem.concat(a, u8, &.{ hub.base, "/batch" });
        const req = try hub.send(a, path, .{ .batch = batch.body.written() });
        batch.pending = .{ .req = req, .scratch = scratch, .path = path, .count = batch.count };
        batch.body.clearRetainingCapacity();
        batch.count = 0;
    }

    pub fn wait(batch: *Batch) !void {
        if (batch.pending) |*p| {
            defer batch.pending = null;
            defer p.scratch.deinit();
            defer p.req.deinit();
            const a = p.scratch.allocator();
            const response = try receive(&p.req, a, p.path, .batch);
            try checkBatch(a, response.body, p.count);
        }
    }
};

fn checkBatch(a: Allocator, body: Str, count: usize) !void {
    const Result = struct {
        success: bool,
        processed: usize,
        succeeded: usize,
        failed: []const struct { path: Str, @"error": Str } = &.{},
    };
    const result = try json(Result, a, body);
    if (result.failed.len != 0) {
        const first = result.failed[0];
        std.log.err("Hub rejected {d} paths including {f} ({f})", .{
            result.failed.len, std.zig.fmtString(first.path), std.zig.fmtString(first.@"error"),
        });
        return error.BatchFailed;
    }
    if (!result.success or result.processed != count or result.succeeded != count)
        return error.BatchFailed;
}

fn json(comptime T: type, arena: Allocator, raw: Str) !T {
    return std.json.parseFromSliceLeaky(T, arena, raw, .{ .ignore_unknown_fields = true });
}

pub fn trusted(url: Str) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (uri.user != null or uri.password != null or uri.host == null) return false;
    return mem.eql(u8, uri.scheme, "https") or mem.startsWith(u8, url, "http://127.0.0.1:");
}

const Request = union(enum) { get, tree, create: []u8, batch: []u8 };
const Response = struct { body: Str, next: ?Str };

fn request(h: *Hub, arena: Allocator, path: Str, action: Request) !Response {
    var req = try h.send(arena, path, action);
    defer req.deinit();
    return receive(&req, arena, path, std.meta.activeTag(action));
}

fn send(h: *Hub, arena: Allocator, path: Str, action: Request) !std.http.Client.Request {
    const url = try mem.concat(arena, u8, &.{ h.origin, path });
    const payload: ?[]u8 = switch (action) {
        .get, .tree => null,
        .create, .batch => |data| data,
    };
    const content_type = if (action == .batch) "application/x-ndjson" else "application/json";
    const method: std.http.Method = if (payload != null) .POST else .GET;
    var req = try h.http.request(method, try std.Uri.parse(url), .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .authorization = if (h.bearer) |auth| .{ .override = auth } else .omit,
            .accept_encoding = .{ .override = if (action == .tree) "gzip" else "identity" },
            .content_type = if (payload == null) .omit else .{ .override = content_type },
        },
    });
    errdefer req.deinit();
    if (payload) |data| try req.sendBodyComplete(data) else try req.sendBodiless();
    return req;
}

fn receive(req: *std.http.Client.Request, arena: Allocator, path: Str, action: std.meta.Tag(Request)) !Response {
    var res = try req.receiveHead(&.{});
    switch (res.head.status) {
        .ok, .created => {},
        .unprocessable_entity => if (action != .batch) return error.HubRequestFailed,
        .unauthorized => return error.Unauthorized,
        .forbidden => return error.Forbidden,
        .not_found => return error.BucketNotFound,
        .too_many_requests => return error.RateLimited,
        else => |status| {
            std.log.err("Hub returned HTTP {d} for {s}", .{ @backingInt(status), path });
            return error.HubRequestFailed;
        },
    }
    var next: ?Str = null;
    if (action == .tree) {
        var headers = res.head.iterateHeaders();
        while (headers.next()) |hdr| {
            if (!std.ascii.eqlIgnoreCase(hdr.name, "link")) continue;
            const link = try parse.nextLink(hdr.value) orelse continue;
            // Reading the body can invalidate the header storage.
            next = try arena.dupe(u8, link);
            break;
        }
    }
    const encoding = res.head.content_encoding;
    const raw = try res.reader(&.{}).allocRemaining(arena, .limited(max_body));
    const body = switch (encoding) {
        .identity => raw,
        .gzip => try gunzip(arena, raw),
        else => return error.UnsupportedEncoding,
    };
    return .{ .body = body, .next = next };
}

const max_body = 32 << 20;

fn gunzip(arena: Allocator, raw: Str) !Str {
    var input = std.Io.Reader.fixed(raw);
    var decoder = std.compress.flate.Decompress.init(&input, .gzip, &.{});
    const body = try decoder.reader.allocRemaining(arena, .limited(max_body));
    const footer = decoder.container_metadata.gzip;
    if (input.bufferedLen() != 0 or footer.count != body.len or
        footer.crc != std.hash.Crc32.hash(body)) return error.InvalidGzip;
    return body;
}

test "reject a corrupt or incomplete compressed tree page" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var page = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\x8b\x8e\x05\x00\x29\xbb\x4c\x0d\x02\x00\x00\x00".*;
    try t.expectEqualStrings("[]", try gunzip(a, &page));
    try t.expectError(error.ReadFailed, gunzip(a, page[0 .. page.len - 1]));
    page[page.len - 8] ^= 1;
    try t.expectError(error.InvalidGzip, gunzip(a, &page));
}
