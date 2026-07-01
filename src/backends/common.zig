const std = @import("std");

pub const Callback = *const fn (ctx: ?*anyopaque, path: []const u8) void;

pub const WaitResult = enum {
    dirty,
    timeout,
};

pub fn triggerMatching(w: anytype, changed_path: []const u8) bool {
    var any_dirty = false;
    for (w.paths.keys()) |watched_path| {
        if (pathMatches(changed_path, watched_path)) {
            w.callback(w.callback_ctx, watched_path);
            any_dirty = true;
        }
    }
    return any_dirty;
}

pub fn triggerAll(w: anytype) bool {
    var any_dirty = false;
    for (w.paths.keys()) |path| {
        w.callback(w.callback_ctx, path);
        any_dirty = true;
    }
    return any_dirty;
}

pub fn pathMatches(changed_path: []const u8, watched_path: []const u8) bool {
    if (std.mem.eql(u8, changed_path, watched_path)) return true;
    if (std.fs.path.dirname(changed_path)) |dirname| {
        if (std.mem.eql(u8, dirname, watched_path)) return true;
    }
    return dirStartsWith(changed_path, watched_path);
}

pub fn dirStartsWith(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, path, prefix)) return true;
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    if (path.len == prefix.len) return true;
    return path[prefix.len] == std.fs.path.sep_posix;
}

pub fn parentDir(gpa: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    const dirname = std.fs.path.dirname(path) orelse std.fs.path.sep_str;
    return gpa.dupeZ(u8, dirname);
}

pub fn statPath(w: anytype, path: []const u8) ?std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(w.io, path, .{}) catch null;
}
