const builtin = @import("builtin");
const std = @import("std");
const common = @import("backends/common.zig");

const Watcher = @This();
const Allocator = std.mem.Allocator;
const FSEvents = @import("backends/FSEvents.zig");
const Inotify = @import("backends/Inotify.zig");

pub const Callback = common.Callback;
pub const WaitResult = common.WaitResult;

pub const Options = struct {
    io: std.Io,
    cwd_path: []const u8,
    callback: Callback,
    callback_ctx: ?*anyopaque = null,
    polling_interval_ms: u64 = 500,
    force_polling: bool = false,
};

gpa: Allocator,
io: std.Io,
cwd_path: []const u8,
callback: Callback,
callback_ctx: ?*anyopaque,
paths: std.StringArrayHashMapUnmanaged(void),
backend: Backend,
polling_interval_ms: u64,

const BackendTag = enum { fsevents, inotify, polling };

const Backend = union(BackendTag) {
    fsevents: FSEvents,
    inotify: Inotify,
    polling: Polling,
};

pub fn init(gpa: Allocator, options: Options) !Watcher {
    const cwd_path = try gpa.dupe(u8, options.cwd_path);
    errdefer gpa.free(cwd_path);

    var watcher: Watcher = .{
        .gpa = gpa,
        .io = options.io,
        .cwd_path = cwd_path,
        .callback = options.callback,
        .callback_ctx = options.callback_ctx,
        .paths = .empty,
        .backend = .{ .polling = .{} },
        .polling_interval_ms = options.polling_interval_ms,
    };
    errdefer watcher.paths.deinit(gpa);

    if (options.force_polling) return watcher;

    watcher.backend = switch (builtin.os.tag) {
        .macos => .{ .fsevents = try FSEvents.init() },
        .linux => .{ .inotify = Inotify.init() catch .{} },
        else => .{ .polling = .{} },
    };
    return watcher;
}

pub fn deinit(w: *Watcher) void {
    switch (w.backend) {
        .fsevents => |*fse| if (builtin.os.tag == .macos) fse.deinit(w.gpa),
        .inotify => |*ino| if (builtin.os.tag == .linux) ino.deinit(w.gpa),
        .polling => |*polling| polling.deinit(w.gpa),
    }
    for (w.paths.keys()) |path| w.gpa.free(path);
    w.paths.deinit(w.gpa);
    w.gpa.free(w.cwd_path);
    w.* = undefined;
}

pub fn addPath(w: *Watcher, path: []const u8) !void {
    var one = [_][]const u8{path};
    try w.setPaths(&one);
}

pub fn setPaths(w: *Watcher, paths: []const []const u8) !void {
    for (w.paths.keys()) |old_path| w.gpa.free(old_path);
    w.paths.clearRetainingCapacity();

    for (paths) |path| {
        const resolved = try resolvePath(w.gpa, w.cwd_path, path);
        errdefer w.gpa.free(resolved);
        const gop = try w.paths.getOrPut(w.gpa, resolved);
        if (gop.found_existing) {
            w.gpa.free(resolved);
        } else {
            gop.value_ptr.* = {};
        }
    }

    try w.configureBackend();
}

pub fn wait(w: *Watcher, timeout_ms: ?u64) !WaitResult {
    return switch (w.backend) {
        .fsevents => |*fse| if (builtin.os.tag == .macos)
            try fse.wait(w, timeout_ms)
        else
            unreachable,
        .inotify => |*ino| if (builtin.os.tag == .linux)
            try ino.wait(w, timeout_ms)
        else
            unreachable,
        .polling => |*polling_backend| try polling_backend.wait(w, timeout_ms),
    };
}

/// Non-blocking check. This is handy for loops that already own their sleep/tick cadence.
pub fn poll(w: *Watcher) !bool {
    const result = try w.wait(0);
    return result == .dirty;
}

fn configureBackend(w: *Watcher) !void {
    switch (w.backend) {
        .fsevents => |*fse| if (builtin.os.tag == .macos) try fse.setPaths(w),
        .inotify => |*ino| if (builtin.os.tag == .linux) try ino.setPaths(w),
        .polling => |*polling_backend| try polling_backend.setPaths(w),
    }
}

fn resolvePath(gpa: Allocator, cwd_path: []const u8, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolvePosix(gpa, &.{path});
    return std.fs.path.resolvePosix(gpa, &.{ cwd_path, path });
}

const Polling = struct {
    snapshots: std.StringArrayHashMapUnmanaged(?std.Io.File.Stat) = .empty,

    fn deinit(p: *Polling, gpa: Allocator) void {
        for (p.snapshots.keys()) |path| gpa.free(path);
        p.snapshots.deinit(gpa);
    }

    fn setPaths(p: *Polling, w: *Watcher) !void {
        for (p.snapshots.keys()) |old_path| w.gpa.free(old_path);
        p.snapshots.clearRetainingCapacity();

        for (w.paths.keys()) |path| {
            const owned_path = try w.gpa.dupe(u8, path);
            errdefer w.gpa.free(owned_path);
            try p.snapshots.put(w.gpa, owned_path, common.statPath(w, path));
        }
    }

    fn wait(p: *Polling, w: *Watcher, timeout_ms: ?u64) !WaitResult {
        if (timeout_ms) |ms| {
            if (ms > 0) try std.Io.sleep(w.io, .fromMilliseconds(@intCast(ms)), .awake);
        } else {
            try std.Io.sleep(w.io, .fromMilliseconds(@intCast(w.polling_interval_ms)), .awake);
        }
        return if (p.scan(w)) .dirty else .timeout;
    }

    fn scan(p: *Polling, w: *Watcher) bool {
        var any_dirty = false;
        for (p.snapshots.keys(), p.snapshots.values()) |path, *snapshot| {
            const current = common.statPath(w, path);
            if (!sameStat(snapshot.*, current)) {
                snapshot.* = current;
                w.callback(w.callback_ctx, path);
                any_dirty = true;
            }
        }
        return any_dirty;
    }

    fn sameStat(a: ?std.Io.File.Stat, b: ?std.Io.File.Stat) bool {
        if (a == null or b == null) return a == null and b == null;
        const lhs = a.?;
        const rhs = b.?;
        return lhs.kind == rhs.kind and
            lhs.size == rhs.size and
            lhs.mtime.nanoseconds == rhs.mtime.nanoseconds and
            lhs.ctime.nanoseconds == rhs.ctime.nanoseconds;
    }
};

test "polling watcher reports changed files" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "watched.txt", .data = "one" });
    const cwd_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(cwd_path);

    const State = struct {
        dirty: bool = false,

        fn onDirty(ctx: ?*anyopaque, path: []const u8) void {
            _ = path;
            const state: *@This() = @ptrCast(@alignCast(ctx));
            state.dirty = true;
        }
    };

    var state: State = .{};
    var watcher = try Watcher.init(gpa, .{
        .io = std.testing.io,
        .cwd_path = cwd_path,
        .callback = State.onDirty,
        .callback_ctx = &state,
        .force_polling = true,
    });
    defer watcher.deinit();

    try watcher.setPaths(&.{"watched.txt"});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "watched.txt", .data = "two" });

    try std.testing.expectEqual(WaitResult.dirty, try watcher.wait(0));
    try std.testing.expect(state.dirty);
}
