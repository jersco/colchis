const std = @import("std");
const common = @import("common.zig");

const Inotify = @This();
const Allocator = std.mem.Allocator;
const WaitResult = common.WaitResult;

fd: std.posix.fd_t = -1,
dirs: std.StringArrayHashMapUnmanaged(i32) = .empty,
wd_to_dir: std.AutoArrayHashMapUnmanaged(i32, []const u8) = .empty,

const linux = std.os.linux;
const posix = std.posix;

const event_mask =
    linux.IN.MODIFY |
    linux.IN.ATTRIB |
    linux.IN.CLOSE_WRITE |
    linux.IN.MOVED_FROM |
    linux.IN.MOVED_TO |
    linux.IN.CREATE |
    linux.IN.DELETE |
    linux.IN.DELETE_SELF |
    linux.IN.MOVE_SELF;

pub fn init() !Inotify {
    const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    switch (linux.errno(rc)) {
        .SUCCESS => return .{ .fd = @intCast(rc) },
        .MFILE, .NFILE => return error.ProcessFdQuotaExceeded,
        .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
}

pub fn deinit(ino: *Inotify, gpa: Allocator) void {
    if (ino.fd >= 0) std.Io.Threaded.closeFd(ino.fd);
    for (ino.dirs.keys()) |path| gpa.free(path);
    ino.dirs.deinit(gpa);
    ino.wd_to_dir.deinit(gpa);
}

pub fn setPaths(ino: *Inotify, w: anytype) !void {
    ino.clear(w.gpa);
    for (w.paths.keys()) |path| {
        if (common.statPath(w, path)) |stat| {
            if (stat.kind == .directory) {
                try ino.addRecursiveDir(w.gpa, path);
                continue;
            }
        }
        const dir = try common.parentDir(w.gpa, path);
        defer w.gpa.free(dir);
        try ino.addDir(w.gpa, dir);
    }
}

fn clear(ino: *Inotify, gpa: Allocator) void {
    for (ino.dirs.values()) |wd| _ = linux.inotify_rm_watch(ino.fd, wd);
    for (ino.dirs.keys()) |path| gpa.free(path);
    ino.dirs.clearRetainingCapacity();
    ino.wd_to_dir.clearRetainingCapacity();
}

fn addDir(ino: *Inotify, gpa: Allocator, path: []const u8) !void {
    if (ino.dirs.contains(path)) return;

    const path_z = try gpa.dupeZ(u8, path);
    errdefer gpa.free(path_z);

    const rc = linux.inotify_add_watch(ino.fd, path_z, event_mask);
    switch (linux.errno(rc)) {
        .SUCCESS => {
            const wd: i32 = @intCast(rc);
            try ino.dirs.put(gpa, path_z, wd);
            try ino.wd_to_dir.put(gpa, wd, path_z);
        },
        .NOENT, .NOTDIR, .ACCES, .PERM => {},
        .NOMEM => return error.OutOfMemory,
        .NOSPC => return error.SystemResources,
        else => return error.Unexpected,
    }
}

fn addRecursiveDir(ino: *Inotify, gpa: Allocator, path: []const u8) !void {
    try ino.addDir(gpa, path);

    var dir = std.fs.openDirAbsolute(path, .{ .iterate = true }) catch return;
    defer dir.close();

    var iterator = dir.iterate();
    while (try iterator.next()) |entry| {
        if (entry.kind != .directory) continue;
        const child = try std.fs.path.join(gpa, &.{ path, entry.name });
        defer gpa.free(child);
        try ino.addRecursiveDir(gpa, child);
    }
}

pub fn wait(ino: *Inotify, w: anytype, timeout_ms: ?u64) !WaitResult {
    var fds = [_]posix.pollfd{.{
        .fd = ino.fd,
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    const timeout: i32 = if (timeout_ms) |ms| @intCast(@min(ms, @as(u64, std.math.maxInt(i32)))) else -1;
    if (try posix.poll(&fds, timeout) == 0) return .timeout;

    var any_dirty = false;
    var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const bytes_read = posix.read(ino.fd, &buffer) catch |err| switch (err) {
            error.WouldBlock => break,
            else => return err,
        };
        if (bytes_read == 0) break;

        var offset: usize = 0;
        while (offset < bytes_read) {
            const event: *const linux.inotify_event = @ptrCast(@alignCast(&buffer[offset]));
            offset += @sizeOf(linux.inotify_event) + event.len;

            if ((event.mask & linux.IN.Q_OVERFLOW) != 0) {
                any_dirty = common.triggerAll(w) or any_dirty;
                continue;
            }

            const dir_path = ino.wd_to_dir.get(event.wd) orelse continue;
            const changed_path = if (event.getName()) |name|
                try std.fs.path.join(w.gpa, &.{ dir_path, name })
            else
                try w.gpa.dupe(u8, dir_path);
            defer w.gpa.free(changed_path);

            if ((event.mask & linux.IN.CREATE) != 0 and (event.mask & linux.IN.ISDIR) != 0) {
                try ino.addRecursiveDir(w.gpa, changed_path);
            }

            any_dirty = common.triggerMatching(w, changed_path) or any_dirty;
        }
    }
    return if (any_dirty) .dirty else .timeout;
}
