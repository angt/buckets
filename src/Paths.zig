const Paths = @This();
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const fs = Io.Dir.path;
const Str = []const u8;

// A whole bucket maps to one local root.
root: ?Str = null,
cwd: ?Str = null,
items: std.StringArrayHashMapUnmanaged(bool) = .empty,

pub fn check(path: Str) !void {
    if (fs.componentIterator(path).root() != null) return error.InvalidPath;
    if (!std.unicode.utf8ValidateSlice(path) or mem.findAny(u8, path, "\\\x00") != null)
        return error.InvalidPath;
    var parts = mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or mem.eql(u8, part, ".") or mem.eql(u8, part, ".."))
            return error.InvalidPath;
    }
}

// Expand only leading parents. Leave named components for the no-follow walk.
fn pushPath(p: *Paths, io: Io, arena: mem.Allocator, arg: Str) !Str {
    var parts = fs.componentIterator(arg);
    if (parts.root() != null) return arg;
    var base: ?Str = null;
    while (parts.next()) |part| {
        if (mem.eql(u8, part.name, ".")) continue;
        if (!mem.eql(u8, part.name, "..")) {
            const dir = base orelse return arg;
            return fs.join(arena, &.{ dir, arg[part.path.len - part.name.len ..] });
        }
        if (p.cwd == null) p.cwd = try std.process.currentPathAlloc(io, arena);
        base = fs.dirname(base orelse p.cwd.?) orelse return error.InvalidPath;
    }
    const dir = base orelse return arg;
    return fs.join(arena, &.{ dir, "." });
}

pub fn add(p: *Paths, io: Io, arena: mem.Allocator, input: Str, push: bool) !void {
    if (p.root != null) return error.Usage;
    const arg = if (push) try p.pushPath(io, arena, input) else input;
    if (fs.isAbsolute(arg)) {
        if (!push) return error.InvalidPath;
        var parts = fs.componentIterator(arg);
        const last = parts.last() orelse return error.InvalidPath;
        const contents = mem.eql(u8, last.name, ".");
        const source = if (contents) parts.previous() orelse return error.InvalidPath else last;
        try check(source.name);
        while (parts.previous()) |part| {
            if (mem.eql(u8, part.name, "..")) return error.InvalidPath;
        }
        if (!contents) return p.items.put(arena, source.path, false);
        if (p.items.count() != 0) return error.Usage;
        p.root = source.path;
        return;
    }
    var path = mem.trimEnd(u8, arg, "/");
    while (mem.cutPrefix(u8, path, "./")) |rest| path = rest;
    const root = if (mem.eql(u8, path, ".")) path else mem.cutSuffix(u8, path, "/.");
    if (root) |dir| {
        if (p.items.count() != 0) return error.Usage;
        if (!mem.eql(u8, dir, ".")) try check(dir);
        p.root = dir;
        return;
    }
    try check(path);
    try p.items.put(arena, path, false);
}

fn lookup(p: *const Paths, path: Str) ?*bool {
    var name = path;
    while (true) {
        if (p.items.getPtr(name)) |found| return found;
        name = fs.dirname(name) orelse return null;
    }
}

// Only relative selections keep their ancestors in the bucket key.
pub fn resolve(p: *Paths, bucket: Str) Str {
    if (p.items.count() == 0) return p.root orelse bucket;
    var i = p.items.count();
    while (i != 0) {
        i -= 1;
        const path = p.items.keys()[i];
        if (fs.isAbsolute(path)) continue;
        const dir = fs.dirname(path) orelse continue;
        if (p.lookup(dir) != null) p.items.swapRemoveAt(i);
    }
    return ".";
}

pub fn matches(p: *Paths, path: Str) bool {
    const found = p.lookup(path) orelse return false;
    found.* = true;
    return true;
}

pub fn checkMatches(p: *const Paths) !void {
    for (p.items.keys(), p.items.values()) |path, found| {
        if (found) continue;
        std.log.err("no such bucket path: {f}", .{std.zig.fmtString(path)});
        return error.FileNotFound;
    }
}

test "bucket keys are relative, unambiguous UTF-8 paths" {
    const invalid = [_]Str{
        "",     "a//b",      "/",    "./file", "dir/../x",
        "../x", "/tmp/file", "a\\x", "a\x00b", "\xff",
    };
    for (invalid) |key| try std.testing.expectError(error.InvalidPath, check(key));
    try check("é/.hidden/hello world");
}

test "leading parents select local push sources only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const cwd = try fs.join(a, &.{ fs.sep_str, "tmp", "project", "work" });
    var paths: Paths = .{ .cwd = cwd };
    try paths.add(io, a, "../file", true);
    try paths.add(io, a, "../../data", true);
    try std.testing.expect(paths.items.contains(try fs.join(a, &.{ fs.sep_str, "tmp", "project", "file" })));
    try std.testing.expect(paths.items.contains(try fs.join(a, &.{ fs.sep_str, "tmp", "data" })));
    try std.testing.expectError(error.Usage, paths.add(io, a, "..", true));

    var root: Paths = .{ .cwd = cwd };
    try std.testing.expectError(error.InvalidPath, root.add(io, a, "../file", false));
    try std.testing.expectError(error.InvalidPath, root.add(io, a, "../work/../file", true));
    try std.testing.expectError(error.InvalidPath, root.add(io, a, "../../..", true));
    try root.add(io, a, "..", true);
    try std.testing.expectEqualStrings(fs.dirname(cwd).?, root.resolve("bucket"));
}
