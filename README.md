<p align="center"><img src="assets/sofabuffers_logo.png" alt="SofaBuffers" height="140"></p>

# SofaBuffers

<b>Structured Objects For Anyone</b><br>
<i>... so optimized, feels amazing.</i>

[Would you like to know more?](https://github.com/sofa-buffers)

## SofaBuffers Zig library

[![CI](https://github.com/sofa-buffers/corelib-zig/actions/workflows/ci.yml/badge.svg)](https://github.com/sofa-buffers/corelib-zig/actions/workflows/ci.yml)
[![Coverage](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fsofa-buffers%2Fcorelib-zig%2Fbadges%2Fcoverage.json)](https://github.com/sofa-buffers/corelib-zig/actions/workflows/ci.yml)
[![Docs](https://img.shields.io/badge/docs-GitHub%20Pages-1f7feb)](https://sofa-buffers.github.io/corelib-zig/)

[GitHub repository](https://github.com/sofa-buffers/corelib-zig)

A **fast**, **streaming** Zig implementation of the SofaBuffers (*Sofab*) serialization
format. The codec never allocates. Messages of any size are written and read through small
buffers, and the bytes are identical to every other SofaBuffers library.

It is the runtime for **generated code**: [`sofabgen`](https://github.com/sofa-buffers/generator) emits one struct per
message that calls the primitives here. The wire format is specified in the [SofaBuffers documentation](https://github.com/sofa-buffers/documentation).

### Requirements

**Zig 0.16 or 0.17.** CI runs the tests on 0.16.0 and on the newest release.

```bash
zig fetch --save git+https://github.com/sofa-buffers/corelib-zig#v0.12.0
```

```zig
// build.zig
const corelib = b.dependency("sofa_buffers_corelib", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("sofab", corelib.module("sofab"));
```

```zig
const sofab = @import("sofab");
```

### Dependencies

None, only the Zig standard library.

## Why this design

| Goal | How |
|------|-----|
| Streaming **out** | `OStream` writes into a caller buffer and calls a flush callback when it fills, so a message can exceed the buffer. |
| Streaming **in** | `IStream.feed` takes chunks of any size; a message may split at any byte. |
| No unnecessary copies | Payloads are passed on as a slice of the input; only an item cut by a chunk boundary is copied. |
| No allocation | The codec takes no allocator. |
| Small footprint | No dependencies, fixed-size state. |
| Raw speed | Pointer-advancing varint code, float arrays copied as blocks, visitor calls resolved at compile time. |
| Type safety | Element widths are checked at compile time. |
| Canonical output in one pass | `writeSequenceBeginLazy` holds a sequence header back until the sequence has content. |
| Cross-language compatibility | The shared conformance vectors run in the test suite, also on a big-endian machine. |

## Usage

### Serialize

```zig
const sofab = @import("sofab");

var buf: [64]u8 = undefined;
var os = sofab.OStream.init(&buf);
try os.writeUnsigned(1, 42);
try os.writeSigned(2, -7);
try os.writeString(3, "hi");
const message = buf[0..os.bytesUsed()];
```

Open a nested message with `writeSequenceBeginLazy(id)`:

```zig
try os.writeSequenceBeginLazy(4);
try os.writeUnsigned(1, 99);
try os.writeSequenceEnd(); // struct/union field, or an array field:
                           // a sequence that got no content vanishes entirely
```

The closer depends on the position in the schema, not on the value:

| Position | Closer | A sequence without content |
|---|---|---|
| `struct` / `union` field, array field | `writeSequenceEnd` | is not written |
| `struct`, `union` or array **inside** an array | `writeSequenceEndKeep` | is written as an empty frame |

### Serialize stream

```zig
const Sink = struct {
    list: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    fn push(ctx: ?*anyopaque, chunk: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.list.appendSlice(self.gpa, chunk) catch @panic("oom");
    }
};

var out: Sink = .{ .gpa = gpa }; // or a socket / file writer
var scratch: [16]u8 = undefined;
var os = sofab.OStream.initFlush(&scratch, 0, &out, Sink.push);
for (0..1000) |i| try os.writeUnsigned(@intCast(i), i);
_ = os.flush(); // push the tail
```

### Deserialize

Pass a pointer to a struct with the callbacks you need; other fields are skipped.

```zig
const My = struct {
    a: u64 = 0,
    b: i64 = 0,
    s: [16]u8 = undefined,
    s_len: usize = 0,

    pub fn unsigned(self: *@This(), id: sofab.Id, v: u64) void {
        if (id == 1) self.a = v;
    }
    pub fn signed(self: *@This(), id: sofab.Id, v: i64) void {
        if (id == 2) self.b = v;
    }
    pub fn string(self: *@This(), id: sofab.Id, total: usize, offset: usize, chunk: []const u8) void {
        _ = total;
        if (id == 3) {
            @memcpy(self.s[offset..][0..chunk.len], chunk);
            self.s_len = offset + chunk.len;
        }
    }
    // blob, fp32, fp64, arrayBegin, sequenceBegin, sequenceEnd … as needed
};

var sink: My = .{};
_ = try sofab.decode(message, &sink); // .complete at a clean message boundary
// sink.a == 42, sink.b == -7, sink.s[0..sink.s_len] == "hi"
```

| Callback | Called |
|---|---|
| `fixlenBegin` | at the length of a string, blob or float, before its payload |
| `arrayBegin` | at the element count of an array, before its elements |
| `fp32Run`, `fp64Run` | with as many float array elements as the chunk holds, as bytes |
| `sequenceBegin`, `sequenceEnd` | around a nested message. Without `sequenceBegin`, nested messages are skipped as a whole. |

```zig
pub fn fp32Run(self: *@This(), id: sofab.Id, run: []const [4]u8) void {
    if (id == 4) self.levels.pushRun(run, &self.invalid); // levels: sofab.FixedArray(f32, 64)
}
```

### Deserialize stream

```zig
var sink: My = .{};
var is = sofab.IStream.init();
var status = sofab.Status.complete; // fed nothing: at a field boundary
while (transport.nextChunk()) |chunk| { // 7 bytes at a time, or 1, or 64k
    status = try is.feed(chunk, &sink); // error.InvalidMessage on malformed input
}
switch (status) {
    .complete => {},
    .incomplete => {}, // stream ended mid-message: your framing decides
    .invalid => {},    // unreachable after a `try` — see below
}
```

| Result of `feed` | Meaning |
|---|---|
| `.complete` | the bytes end at a field boundary |
| `.incomplete` | the bytes end inside a field or an open sequence; feed more, or treat it as truncation at the end of input |
| `error.InvalidMessage` | malformed message |
| `error.LimitExceeded` | a callback reported that a configured limit was exceeded |

There is no finish step; feed an empty chunk to ask again. After an error, every further
`feed` returns it again until `reset()`.

### UTF-8 validation (`SOFAB_STRICT_UTF8`)

| Build option | Strings |
|---|---|
| `-Dstrict_utf8=true` (default) | checked: `error.InvalidArgument` on encode; on decode, generated code calls `sofab.utf8Valid` and reports `error.InvalidMessage` |
| `-Dstrict_utf8=false` | not checked. The library is then **not strict**: it reads and writes strings that other SofaBuffers libraries reject. |

Use `blob` for bytes that are not text; it is never checked. `sofab.STRICT_UTF8` tells which
build this is.

### Code generator

`sofabgen --lang zig` emits one struct per message. For this schema

```yaml
messages:
  point:
    summary: A 2D point.
    payload:
      x: { id: 1, type: i32 }
      y: { id: 2, type: i32 }
```

it looks like this, shortened:

```zig
// Code generated by sofabgen; DO NOT EDIT.
const std = @import("std");
const sofab = @import("sofab");

/// The errors of the corelib, and the one for a truncated message.
pub const DecodeError = sofab.Error || error{IncompleteMessage};

/// A 2D point.
pub const Point = struct {
    x: i32 = 0,
    y: i32 = 0,

    /// Worst-case encoded size of this message, derived from the schema.
    pub const MAX_SIZE: usize = 12;

    /// Streaming out: write the fields into any OStream.
    pub fn serialize(self: *const Point, os: *sofab.OStream) sofab.Error!void {
        if (self.x != 0) try os.writeSigned(1, self.x);
        if (self.y != 0) try os.writeSigned(2, self.y);
    }

    /// One-shot: a buffer of MAX_SIZE bytes, trimmed to the bytes written.
    pub fn encode(self: *const Point, alloc: std.mem.Allocator) (sofab.Error || std.mem.Allocator.Error)![]u8 {
        const buf = try alloc.alloc(u8, MAX_SIZE);
        errdefer alloc.free(buf);
        var os = sofab.OStream.init(buf);
        try self.serialize(&os);
        return alloc.realloc(buf, os.bytesUsed());
    }

    /// One-shot: strings, blobs and arrays would be copied into `alloc`.
    pub fn decode(alloc: std.mem.Allocator, data: []const u8) DecodeError!Point {
        var m: Point = .{};
        var v: _Point__Visitor = .{ .m = &m, .alloc = alloc };
        const st = try sofab.decode(data, &v);
        if (v.inv) return error.InvalidMessage;
        if (st == .incomplete) return error.IncompleteMessage;
        return m;
    }

    pub const Decoder = struct {
        is: sofab.IStream = sofab.IStream.init(),
        v: _Point__Visitor,

        /// Feed the next chunk, of any size.
        pub fn feed(self: *Decoder, chunk: []const u8) DecodeError!sofab.Status {
            const st = try self.is.feed(chunk, &self.v);
            if (self.v.inv) return error.InvalidMessage;
            return st;
        }

        /// End of input: a message that stops inside a field fails here.
        pub fn finish(self: *Decoder) DecodeError!void {
            if (self.v.inv) return error.InvalidMessage;
            const st = try self.is.feed(&.{}, &self.v);
            if (st == .incomplete) return error.IncompleteMessage;
        }
    };

    /// Streaming in: an incremental decoder filling `out`.
    pub fn decoder(out: *Point, alloc: std.mem.Allocator) Decoder {
        out.* = .{};
        return .{ .v = .{ .m = out, .alloc = alloc } };
    }
};

/// The callbacks of the decoder.
const _Point__Visitor = struct {
    m: *Point,
    alloc: std.mem.Allocator,
    inv: bool = false, // a value outside its schema limit

    pub fn signed(self: *_Point__Visitor, id: sofab.Id, value: sofab.Signed) void {
        switch (id) {
            1 => {
                if (value < -2147483648 or value > 2147483647) {
                    self.inv = true;
                    return;
                }
                self.m.x = @intCast(value);
            },
            2 => {
                if (value < -2147483648 or value > 2147483647) {
                    self.inv = true;
                    return;
                }
                self.m.y = @intCast(value);
            },
            else => {},
        }
    }
};
```

One-shot and streaming:

```zig
// The generated layer allocates; the corelib still does not. An arena
// frees the whole message at once.
var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
defer arena.deinit();
const alloc = arena.allocator();

// --- one-shot: encode()/decode(), thin wrappers over the streaming pair ---
const wire = try (Point{ .x = 3, .y = 4 }).encode(alloc);
const got = try Point.decode(alloc, wire); // got.x == 3, got.y == 4

// --- streaming out: an output buffer smaller than the message + a sink ---
const Sink = struct {
    buf: [Point.MAX_SIZE]u8 = undefined,
    len: usize = 0,
    fn push(ctx: ?*anyopaque, chunk: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        @memcpy(self.buf[self.len..][0..chunk.len], chunk);
        self.len += chunk.len;
    }
};
var sink: Sink = .{};
var scratch: [4]u8 = undefined; // well under MAX_SIZE: the sink drains it
var os = sofab.OStream.initFlush(&scratch, 0, &sink, Sink.push);
try (Point{ .x = 3, .y = 4 }).serialize(&os);
_ = os.flush(); // sink.buf[0..sink.len] is the same message

// --- streaming in: feed the message in chunks of any size ---------------
var out: Point = .{};
var dec = Point.decoder(&out, alloc);
var st = try dec.feed(wire[0..1]); // .incomplete — ended mid-field
st = try dec.feed(wire[1..]); // .complete — ended on a field boundary
try dec.finish(); // end-of-input: a trailing .incomplete fails here
```

### Support layer for generated code

Public helpers that generated code uses. The codec itself never uses them.

| Symbol | Purpose |
|---|---|
| `sofab.FixedArray(T, N)` | an array field with a fixed capacity and the length it actually has |
| `sofab.CollectingSink` | a flush sink that collects a message of unknown size |
| `sofab.PayloadAcc` | join a `string` / `blob` payload that arrives in pieces |
| `sofab.floats.bitsEqual` | compare two float arrays bit by bit: `-0.0` differs from `0.0`, and a NaN equals only the same NaN |
| `sofab.arrays.placeElem` | put a `string` or `blob` element at the index given by its id |
| `sofab.arrays.reserveElem`, `reserveRow` | create the slot of a struct, union or nested element, or a matrix row |
| `sofab.arrays.allocCounted` | allocate a numeric array |
| `sofab.arrays.overIndex`, `overCount` | the checks alone |

```zig
var sink: sofab.CollectingSink = .{ .alloc = alloc };
defer sink.deinit();
var scratch: [512]u8 = undefined;
var os = sofab.OStream.initFlush(&scratch, 0, &sink, sofab.CollectingSink.push);
try os.writeUnsigned(1, 42);
_ = os.flush();
// error.OutOfMemory if any drain was lost: a prefix is never returned as a
// whole message.
const message = try sink.toOwnedSlice();
defer alloc.free(message);
```

The library has no built-in limits. The helpers take one as a `sofab.arrays.Bound`:

| Limit | Use for | Exceeding it |
|---|---|---|
| `.{ .schema = n }` | the schema's `count` | `error.InvalidMessage` |
| `.{ .receiver = n }` | the configured limit of a field without one in the schema | `error.LimitExceeded` |

For strings and blobs, `PayloadAcc.beginCapped` and `takeCapped` check the configured limit.

## Memory handling

| Buffer | Owner | Must stay valid |
|---|---|---|
| Output buffer | caller | until the message is read or flushed |
| Bytes handed to the flush callback | caller | until it returns; copy them, or take the buffer |
| Input buffer or chunk | caller | during the `decode` or `feed` call |
| `string` / `blob` slice in a callback | caller or `IStream` | until the callback returns; copy what you keep |

- **Output buffer.** The library never allocates or grows it. Without a sink, a full buffer
  returns `error.BufferFull`. A sink only ever receives memory inside the installed buffer.
- **Taking the buffer.** A flush callback that keeps the buffer calls `bufferSet` with a new
  one before it returns. The offset given there reserves header room. Without `bufferSet`,
  writing resumes at offset 0 of the same buffer.
- **`MIN_OUTPUT_BUFFER` is `1`** (`sofab.MIN_OUTPUT_BUFFER`). It applies to
  `buffer.len - offset` of a buffer installed with a sink. After a smaller one, every write
  returns `error.InvalidArgument`; the `…Checked` variants of `initOffset`, `initFlush` and
  `bufferSet` report it at once. Without a sink there is no minimum.
- **No wire value decides an allocation in the codec.** It allocates nothing. `OStream` is
  1080 bytes on a 64-bit target, and `IStream` keeps at most 64 bytes of an item cut by a
  chunk boundary. Decoded values land in your struct.
- **The support layer allocates** on behalf of generated code, from the allocator it is given.
- **NaN** is always written as `0x7FC00000` (`fp32`) or `0x7FF8000000000000` (`fp64`). Its
  sign and payload are lost; the decoder passes on the bits it received.

## Build & test

```bash
zig build --release=fast         # the library
zig build test                   # all tests, with the shared conformance vectors from assets/
zig build test --release=fast    # the same in the shipped configuration
./coverage.sh                    # coverage report, fails below 90 %
```

CI also runs the tests on a big-endian machine (s390x, emulated) and on 32-bit x86. The run
prints how many vectors and checks it executed.

### Feature flags

Only `-Dstrict_utf8`, see [UTF-8 validation](#utf-8-validation-sofab_strict_utf8). The full
wire format is always included.

## Benchmarks

```bash
zig build perf                   # CPU cycles and time per operation
zig build bench                  # throughput in MB/s
zig build bench -Dcpu=native     # the same for exactly this CPU
bash bench/run_callgrind.sh      # instructions per operation (needs valgrind)
```

Workloads and output format are the same for every SofaBuffers library ([BENCH_SPEC](https://github.com/sofa-buffers/documentation/blob/main/BENCH_SPEC.md)). The
instruction counts do not depend on the machine's speed; the other two do.
The `blob 1MB` rows mostly measure memory bandwidth. Compare them with each other only.

Results for all languages are in the [arena](https://github.com/sofa-buffers/arena).
