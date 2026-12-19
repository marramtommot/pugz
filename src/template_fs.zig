const std = @import("std");
pub const legacy = @hasDecl(std.fs, "cwd");

pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn write(path: []const u8, data: []const u8) !void {
    if (legacy) return std.fs.cwd().writeFile(.{ .sub_path = path, .data = data });
    return std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = data });
}

pub fn read(allocator: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    if (legacy) return std.fs.cwd().readFileAlloc(allocator, path, limit);
    return std.Io.Dir.cwd().readFileAlloc(io(), path, allocator, .limited(limit));
}

pub fn realpath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (legacy) return std.fs.cwd().realpathAlloc(allocator, path);
    const resolved = try std.Io.Dir.cwd().realPathFileAlloc(io(), path, allocator);
    defer allocator.free(resolved);
    return allocator.dupe(u8, resolved);
}
