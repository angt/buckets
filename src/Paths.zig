const Paths = @This();
const std = @import("std");
const mem = std.mem;
const Str = []const u8;

// A whole bucket maps to one local root. Selected paths are relative to cwd.
root: ?Str = null,
items: std.StringArrayHashMapUnmanaged(bool) = .empty,

pub fn check(path: Str) !void {
    if (!std.unicode.utf8ValidateSlice(path) or mem.findAny(u8, path, "\\\x00") != null)
        return error.InvalidPath;
    var parts = mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or mem.eql(u8, part, ".") or mem.eql(u8, part, ".."))
            return error.InvalidPath;
    }
}

pub fn add(p: *Paths, arena: mem.Allocator, arg: Str) !void {
    if (p.root != null) return error.Usage;
    if (arg.len == 0 or arg[0] == '/') return error.InvalidPath;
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
        name = std.Io.Dir.path.dirname(name) orelse return null;
    }
}

// Drop redundant descendants even when the parent was given last.
pub fn resolve(p: *Paths, bucket: Str) Str {
    if (p.items.count() == 0) return p.root orelse bucket;
    var i = p.items.count();
    while (i != 0) {
        i -= 1;
        const dir = std.Io.Dir.path.dirname(p.items.keys()[i]) orelse continue;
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
