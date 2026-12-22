//! A parent directory is borrowed from the root or opened one component at a time.
const Parent = @This();
const std = @import("std");
const Io = std.Io;
const Str = []const u8;

dir: Io.Dir,
name: Str = "", // Empty for a borrowed directory.

pub const OpenMode = enum { access, iterate, create };

const has_mode = @hasDecl(Io.File.Permissions, "fromMode");
pub const private_file: Io.File.Permissions = if (has_mode) .fromMode(0o600) else .default_file;

// Zig 0.17.1 opens named atomic files write-only. Xet may need to
// read back a split chunk before committing a positional download.
pub fn createReadable(p: Parent, io: Io, name: Str, permissions: Io.File.Permissions) !Io.File.Atomic {
    while (true) {
        var id: u64 = undefined;
        io.random(std.mem.asBytes(&id));
        const tmp = std.fmt.hex(id);
        if (std.ascii.eqlIgnoreCase(&tmp, name)) continue;
        const file = p.dir.createFile(io, &tmp, .{
            .exclusive = true,
            .read = true,
            .permissions = permissions,
        }) catch |err| switch (err) {
            error.PathAlreadyExists, error.DeviceBusy, error.FileBusy => continue,
            else => return err,
        };
        return .{
            .file = file,
            .file_basename_hex = id,
            .file_open = true,
            .file_exists = true,
            .dir = p.dir,
            .close_dir_on_deinit = false,
            .dest_sub_path = name,
        };
    }
}

pub fn replace(io: Io, tmp: *Io.File.Atomic, previous: ?Io.File.Stat) !void {
    if (previous) |old| {
        if (old.kind != .file) return error.UnsafeDestination;
        // Restore only rwx after writing so the umask cannot strip bits on replacement.
        if (has_mode) try tmp.file.setPermissions(io, .fromMode(old.permissions.toMode() & 0o777));
    }
    try tmp.replace(io);
}

pub fn openRoot(io: Io, root: Io.Dir, path: Str, mode: OpenMode) !Io.Dir {
    const parent = try Parent.open(io, root, path, mode == .create);
    defer parent.close(io);
    return openDir(io, parent.dir, Io.Dir.path.basename(path), mode);
}

fn openDir(io: Io, dir: Io.Dir, name: Str, mode: OpenMode) !Io.Dir {
    const opts: Io.Dir.OpenOptions = .{ .iterate = mode == .iterate, .follow_symlinks = false };
    if (mode == .create) return dir.createDirPathOpen(io, name, .{ .open_options = opts });
    return dir.openDir(io, name, opts);
}

// Adjacent paths often share a parent after shell expansion or batch sorting.
pub fn select(p: *Parent, io: Io, root: Io.Dir, path: Str, create: bool) !void {
    const name = Io.Dir.path.dirname(path) orelse "";
    if (std.mem.eql(u8, p.name, name)) return;
    const next = try open(io, root, path, create);
    p.close(io);
    p.* = next;
}

pub fn selectStat(p: *Parent, io: Io, root: Io.Dir, path: Str) !Io.File.Stat {
    try p.select(io, root, path, false);
    return p.stat(io, path);
}

pub fn open(io: Io, root: Io.Dir, path: Str, create: bool) !Parent {
    var p: Parent = .{ .dir = root };
    errdefer p.close(io);
    const name = Io.Dir.path.dirname(path) orelse return p;
    var parts = Io.Dir.path.componentIterator(name);
    if (parts.root()) |base| p = .{ .dir = try openDir(io, root, base, .access), .name = name };
    while (parts.next()) |part| {
        const next = try openDir(io, p.dir, part.name, if (create) .create else .access);
        p.close(io);
        p = .{ .dir = next, .name = name };
    }
    return p;
}

pub fn stat(p: Parent, io: Io, path: Str) !Io.File.Stat {
    return p.dir.statFile(io, Io.Dir.path.basename(path), .{ .follow_symlinks = false });
}

pub fn openFile(p: Parent, io: Io, path: Str) !Io.File {
    return p.dir.openFile(io, Io.Dir.path.basename(path), .{ .follow_symlinks = false });
}

pub fn close(p: Parent, io: Io) void {
    if (p.name.len != 0) p.dir.close(io);
}
