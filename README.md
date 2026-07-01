# Colchis

## Node and TypeScript

The TypeScript package loads the Zig watcher through a Node-API addon. Build
both the native addon and the TS output with:

```sh
npm install
npm run build
```

Example usage:

```ts
import { subscribe } from "colchis";

const subscription = await subscribe(process.cwd(), (error) => {
  if (error) throw error;
  console.log("something changed");
});

await subscription.unsubscribe();
```

The callback intentionally does not receive event details. Colchis only reports
that the watched root is dirty; callers can run their own indexing logic after
that signal.

## Finding macOS framework types

Apple's framework declarations are available in the macOS SDK installed with
Xcode. To print the path to the active SDK:

```sh
xcrun --show-sdk-path
```

Search the SDK for an FSEvents declaration:

```sh
rg -n "FSEventStreamCallback" \
  "$(xcrun --show-sdk-path)/System/Library/Frameworks"
```

Print the path to the FSEvents header:

```sh
echo "$(xcrun --show-sdk-path)/System/Library/Frameworks/CoreServices.framework/Frameworks/FSEvents.framework/Headers/FSEvents.h"
```

The Core Foundation declarations such as `CFIndex`, `CFOptionFlags`, and
`CFAllocatorContext` are in `CFBase.h`. Print its path with:

```sh
echo "$(xcrun --show-sdk-path)/System/Library/Frameworks/CoreFoundation.framework/Headers/CFBase.h"
```

You can also change into the frameworks directory and explore it normally:

```sh
cd "$(xcrun --show-sdk-path)/System/Library/Frameworks"
```

From there, the relevant headers are:

```text
CoreServices.framework/Frameworks/FSEvents.framework/Headers/FSEvents.h
CoreFoundation.framework/Headers/CFBase.h
```

## Translating C declarations to Zig

The SDK declares the callback approximately as:

```c
typedef void FSEventStreamCallback(
    ConstFSEventStreamRef streamRef,
    void *clientCallBackInfo,
    size_t numEvents,
    void *eventPaths,
    const FSEventStreamEventFlags *eventFlags,
    const FSEventStreamEventId *eventIds
);
```

Common C-to-Zig ABI mappings are:

| C | Zig |
| --- | --- |
| `UInt32` | `u32` |
| `UInt64` | `u64` |
| `size_t` | `usize` |
| `signed long` | `c_long` |
| `unsigned long` | `c_ulong` |
| `void *` | `*anyopaque` |
| nullable `void *` | `?*anyopaque` |
| `const T *` | `*const T` |
| pointer to an array of `T` | `[*]const T` |
| opaque C structure | `opaque {}` |
| C callback | `*const fn (...) callconv(.c)` |

The corresponding Zig callback type is:

```zig
const FSEventStreamRef = *opaque {};
const ConstFSEventStreamRef =
    *const @typeInfo(FSEventStreamRef).pointer.child;

const FSEventStreamEventFlags = u32;
const FSEventStreamEventId = u64;

const FSEventStreamCallback = *const fn (
    stream: ConstFSEventStreamRef,
    client_callback_info: ?*anyopaque,
    num_events: usize,
    event_paths: *anyopaque,
    event_flags: [*]const FSEventStreamEventFlags,
    event_ids: [*]const FSEventStreamEventId,
) callconv(.c) void;
```

The callback documentation says that `event_flags` and `event_ids` each
contain `num_events` elements. Convert those many-item pointers into bounded
slices before iterating:

```zig
const flags = event_flags[0..num_events];
const ids = event_ids[0..num_events];
```

When the stream is created without
`kFSEventStreamCreateFlagUseCFTypes`, `event_paths` is a C array of
null-terminated C strings:

```zig
const paths: [*]const [*:0]const u8 =
    @ptrCast(@alignCast(event_paths));

for (paths[0..num_events]) |path| {
    const slice = std.mem.span(path);
    std.debug.print("{s}\n", .{slice});
}
```

Always check typedefs in the active SDK rather than assuming their width. For
example, macOS defines `CFIndex` as `signed long`, so its ABI-safe Zig type is
`c_long`, not always `i32`.
