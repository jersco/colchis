const std = @import("std");
const colchis = @import("colchis");

const c = @cImport({
    @cInclude("node_api.h");
});

const Allocator = std.mem.Allocator;
const gpa: Allocator = std.heap.smp_allocator;

const Subscription = struct {
    root: []u8,
    tsfn: c.napi_threadsafe_function,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    closed: std.atomic.Value(bool) = .init(false),
    force_polling: bool,
    polling_interval_ms: u64,
    wait_timeout_ms: u64,

    fn cleanup(sub: *Subscription) void {
        if (sub.closed.swap(true, .acq_rel)) return;
        sub.stop.store(true, .release);
        if (sub.thread) |thread| {
            thread.join();
            sub.thread = null;
        }
        _ = c.napi_release_threadsafe_function(sub.tsfn, c.napi_tsfn_release);
    }

    fn destroy(sub: *Subscription) void {
        sub.cleanup();
        gpa.free(sub.root);
        gpa.destroy(sub);
    }
};

const Event = union(enum) {
    dirty,
    failure: []u8,

    fn destroy(event: *Event) void {
        switch (event.*) {
            .dirty => {},
            .failure => |message| gpa.free(message),
        }
        gpa.destroy(event);
    }
};

export fn node_api_module_get_api_version_v1() callconv(.c) i32 {
    return c.NAPI_VERSION;
}

export fn napi_register_module_v1(env: c.napi_env, exports: c.napi_value) callconv(.c) c.napi_value {
    var subscribe_value: c.napi_value = undefined;
    if (c.napi_create_function(env, "subscribe", c.NAPI_AUTO_LENGTH, subscribe, null, &subscribe_value) != c.napi_ok) {
        return exports;
    }
    _ = c.napi_set_named_property(env, exports, "subscribe", subscribe_value);
    return exports;
}

fn subscribe(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [3]c.napi_value = undefined;
    var argc: usize = argv.len;
    var this_arg: c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, &argv, &this_arg, null) != c.napi_ok or argc < 2) {
        return throwTypeError(env, "subscribe(root, callback, options?) expected");
    }

    if (!isType(env, argv[0], c.napi_string) or !isType(env, argv[1], c.napi_function)) {
        return throwTypeError(env, "subscribe root must be a string and callback must be a function");
    }

    const root = getString(env, argv[0]) catch return throwTypeError(env, "failed to read root path");
    errdefer gpa.free(root);

    var options: WatchOptions = .{};
    if (argc >= 3 and isType(env, argv[2], c.napi_object)) {
        options = readOptions(env, argv[2]);
    }

    var resource_name: c.napi_value = undefined;
    if (c.napi_create_string_utf8(env, "colchis:watcher", c.NAPI_AUTO_LENGTH, &resource_name) != c.napi_ok) {
        return throwError(env, "failed to create async resource name");
    }

    var tsfn: c.napi_threadsafe_function = undefined;
    if (c.napi_create_threadsafe_function(
        env,
        argv[1],
        null,
        resource_name,
        0,
        1,
        null,
        null,
        null,
        callJs,
        &tsfn,
    ) != c.napi_ok) {
        return throwError(env, "failed to create thread-safe callback");
    }
    errdefer _ = c.napi_release_threadsafe_function(tsfn, c.napi_tsfn_release);

    const sub = gpa.create(Subscription) catch return throwError(env, "out of memory");
    errdefer gpa.destroy(sub);
    sub.* = .{
        .root = root,
        .tsfn = tsfn,
        .force_polling = options.force_polling,
        .polling_interval_ms = options.polling_interval_ms,
        .wait_timeout_ms = options.wait_timeout_ms,
    };

    sub.thread = std.Thread.spawn(.{}, watchThread, .{sub}) catch {
        return throwError(env, "failed to start watcher thread");
    };

    var subscription_object: c.napi_value = undefined;
    if (c.napi_create_object(env, &subscription_object) != c.napi_ok) {
        sub.destroy();
        return throwError(env, "failed to create subscription object");
    }

    if (c.napi_wrap(env, subscription_object, sub, finalizeSubscription, null, null) != c.napi_ok) {
        sub.destroy();
        return throwError(env, "failed to wrap subscription object");
    }

    var unsubscribe_value: c.napi_value = undefined;
    if (c.napi_create_function(env, "unsubscribe", c.NAPI_AUTO_LENGTH, unsubscribe, null, &unsubscribe_value) != c.napi_ok) {
        return throwError(env, "failed to create unsubscribe function");
    }
    _ = c.napi_set_named_property(env, subscription_object, "unsubscribe", unsubscribe_value);

    return subscription_object;
}

fn unsubscribe(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var this_arg: c.napi_value = undefined;
    var argc: usize = 0;
    if (c.napi_get_cb_info(env, info, &argc, null, &this_arg, null) != c.napi_ok) {
        return throwError(env, "failed to read subscription receiver");
    }

    var raw_sub: ?*anyopaque = null;
    if (c.napi_unwrap(env, this_arg, &raw_sub) != c.napi_ok or raw_sub == null) {
        return throwError(env, "invalid subscription");
    }

    const sub: *Subscription = @ptrCast(@alignCast(raw_sub.?));
    sub.cleanup();

    var undefined_value: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &undefined_value);
    return undefined_value;
}

fn finalizeSubscription(env: c.napi_env, finalize_data: ?*anyopaque, finalize_hint: ?*anyopaque) callconv(.c) void {
    _ = env;
    _ = finalize_hint;
    const sub: *Subscription = @ptrCast(@alignCast(finalize_data orelse return));
    sub.destroy();
}

fn watchThread(sub: *Subscription) void {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    var watcher = colchis.Watcher.init(gpa, .{
        .io = threaded.io(),
        .cwd_path = sub.root,
        .callback = onDirty,
        .callback_ctx = sub,
        .force_polling = sub.force_polling,
        .polling_interval_ms = sub.polling_interval_ms,
    }) catch |err| {
        sendError(sub, err);
        return;
    };
    defer watcher.deinit();

    watcher.setPaths(&.{"."}) catch |err| {
        sendError(sub, err);
        return;
    };

    while (!sub.stop.load(.acquire)) {
        _ = watcher.wait(sub.wait_timeout_ms) catch |err| {
            sendError(sub, err);
            return;
        };
    }
}

fn onDirty(ctx: ?*anyopaque, path: []const u8) void {
    _ = path;
    const sub: *Subscription = @ptrCast(@alignCast(ctx orelse return));
    sendEvent(sub, .dirty);
}

fn sendError(sub: *Subscription, err: anyerror) void {
    const message = std.fmt.allocPrint(gpa, "{s}", .{@errorName(err)}) catch return;
    sendEvent(sub, .{ .failure = message });
}

fn sendEvent(sub: *Subscription, event: Event) void {
    const heap_event = gpa.create(Event) catch return;
    heap_event.* = event;
    const status = c.napi_call_threadsafe_function(sub.tsfn, heap_event, c.napi_tsfn_nonblocking);
    if (status != c.napi_ok) heap_event.destroy();
}

fn callJs(env: c.napi_env, js_callback: c.napi_value, context: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
    _ = context;
    const event: *Event = @ptrCast(@alignCast(data orelse return));
    defer event.destroy();

    var recv: c.napi_value = undefined;
    if (c.napi_get_undefined(env, &recv) != c.napi_ok) return;

    var arg: c.napi_value = undefined;
    switch (event.*) {
        .dirty => {
            if (c.napi_get_null(env, &arg) != c.napi_ok) return;
        },
        .failure => |message| {
            var message_value: c.napi_value = undefined;
            if (c.napi_create_string_utf8(env, message.ptr, message.len, &message_value) != c.napi_ok) return;
            if (c.napi_create_error(env, null, message_value, &arg) != c.napi_ok) return;
        },
    }

    var result: c.napi_value = undefined;
    _ = c.napi_call_function(env, recv, js_callback, 1, &arg, &result);
}

const WatchOptions = struct {
    force_polling: bool = false,
    polling_interval_ms: u64 = 500,
    wait_timeout_ms: u64 = 250,
};

fn readOptions(env: c.napi_env, value: c.napi_value) WatchOptions {
    return .{
        .force_polling = getBoolProperty(env, value, "forcePolling") orelse false,
        .polling_interval_ms = getU32Property(env, value, "pollingIntervalMs") orelse 500,
        .wait_timeout_ms = getU32Property(env, value, "waitTimeoutMs") orelse 250,
    };
}

fn getBoolProperty(env: c.napi_env, object: c.napi_value, name: [*:0]const u8) ?bool {
    var prop: c.napi_value = undefined;
    if (c.napi_get_named_property(env, object, name, &prop) != c.napi_ok) return null;
    if (!isType(env, prop, c.napi_boolean)) return null;
    var value: bool = false;
    if (c.napi_get_value_bool(env, prop, &value) != c.napi_ok) return null;
    return value;
}

fn getU32Property(env: c.napi_env, object: c.napi_value, name: [*:0]const u8) ?u32 {
    var prop: c.napi_value = undefined;
    if (c.napi_get_named_property(env, object, name, &prop) != c.napi_ok) return null;
    if (!isType(env, prop, c.napi_number)) return null;
    var value: u32 = 0;
    if (c.napi_get_value_uint32(env, prop, &value) != c.napi_ok) return null;
    return value;
}

fn getString(env: c.napi_env, value: c.napi_value) ![]u8 {
    var len: usize = 0;
    if (c.napi_get_value_string_utf8(env, value, null, 0, &len) != c.napi_ok) return error.InvalidString;
    const buffer = try gpa.alloc(u8, len + 1);
    defer gpa.free(buffer);
    var copied: usize = 0;
    if (c.napi_get_value_string_utf8(env, value, buffer.ptr, len + 1, &copied) != c.napi_ok) return error.InvalidString;
    return gpa.dupe(u8, buffer[0..copied]);
}

fn isType(env: c.napi_env, value: c.napi_value, expected: c.napi_valuetype) bool {
    var actual: c.napi_valuetype = undefined;
    if (c.napi_typeof(env, value, &actual) != c.napi_ok) return false;
    return actual == expected;
}

fn throwTypeError(env: c.napi_env, message: [*:0]const u8) c.napi_value {
    _ = c.napi_throw_type_error(env, null, message);
    return undefinedValue(env);
}

fn throwError(env: c.napi_env, message: [*:0]const u8) c.napi_value {
    _ = c.napi_throw_error(env, null, message);
    return undefinedValue(env);
}

fn undefinedValue(env: c.napi_env) c.napi_value {
    var value: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &value);
    return value;
}
