const std = @import("std");

const Io = std.Io;

const colchis = @import("colchis");

fn onDirty(ctx: ?*anyopaque, path: []const u8) void {
    _ = ctx;
    std.debug.print("dirty: {s}\n", .{path});
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd_path);

    std.debug.print("{s}", .{cwd_path});

    var watcher = try colchis.Watcher.init(gpa, .{
        .io = io,
        .cwd_path = cwd_path,
        .callback = onDirty,
    });
    defer watcher.deinit();

    try watcher.setPaths(&.{"src"});
}
