//! A NaN has one encoding (CORELIB_PLAN §4.6, §6.5).
//!
//! Every float keeps its exact bits, except NaN: the encoder writes each one as the
//! canonical pattern, the decoder accepts each one and delivers a NaN. The shared
//! vectors cannot carry a NaN (JSON has none), so §6.5 asks every port for this
//! suite: fp32 and fp64, scalar and array element, encode and decode. The wire is
//! compared as bytes, never as float values.

const std = @import("std");
const sofab = @import("sofab");
const common = @import("common.zig");
const testing = std.testing;

fn Bits(comptime T: type) type {
    return @Int(.unsigned, @bitSizeOf(T));
}

/// `in` is handed to the encoder, `wire` must come out.
fn Probe(comptime T: type) type {
    return struct { in: Bits(T), wire: Bits(T) };
}

fn probes(comptime T: type) []const Probe(T) {
    return if (T == f32) &.{
        .{ .in = 0x7FC00000, .wire = 0x7FC00000 }, // canonical
        .{ .in = 0x7FC00001, .wire = 0x7FC00000 }, // quiet, with payload
        .{ .in = 0x7F800001, .wire = 0x7FC00000 }, // signaling
        .{ .in = 0x7FBFFFFF, .wire = 0x7FC00000 }, // signaling, all payload bits
        .{ .in = 0xFFC00000, .wire = 0x7FC00000 }, // negative quiet
        .{ .in = 0xFF800001, .wire = 0x7FC00000 }, // negative signaling
        .{ .in = 0xFFFFFFFF, .wire = 0x7FC00000 }, // negative quiet, all payload bits
        .{ .in = 0x00000000, .wire = 0x00000000 }, // +0
        .{ .in = 0x80000000, .wire = 0x80000000 }, // -0
        .{ .in = 0x7F800000, .wire = 0x7F800000 }, // +inf
        .{ .in = 0xFF800000, .wire = 0xFF800000 }, // -inf
        .{ .in = 0x00000001, .wire = 0x00000001 }, // smallest subnormal
        .{ .in = 0x7F7FFFFF, .wire = 0x7F7FFFFF }, // largest finite
        .{ .in = 0xFF7FFFFF, .wire = 0xFF7FFFFF },
    } else &.{
        .{ .in = 0x7FF8000000000000, .wire = 0x7FF8000000000000 },
        .{ .in = 0x7FF8000000000001, .wire = 0x7FF8000000000000 }, // quiet, with payload
        .{ .in = 0x7FF0000000000001, .wire = 0x7FF8000000000000 }, // signaling, low word only
        .{ .in = 0x7FF0000100000000, .wire = 0x7FF8000000000000 }, // signaling, high word only
        .{ .in = 0xFFF8000000000000, .wire = 0x7FF8000000000000 },
        .{ .in = 0xFFF0000000000001, .wire = 0x7FF8000000000000 },
        .{ .in = 0xFFFFFFFFFFFFFFFF, .wire = 0x7FF8000000000000 },
        .{ .in = 0x0000000000000000, .wire = 0x0000000000000000 },
        .{ .in = 0x8000000000000000, .wire = 0x8000000000000000 },
        .{ .in = 0x7FF0000000000000, .wire = 0x7FF0000000000000 },
        .{ .in = 0xFFF0000000000000, .wire = 0xFFF0000000000000 },
        .{ .in = 0x0000000000000001, .wire = 0x0000000000000001 },
        .{ .in = 0x7FEFFFFFFFFFFFFF, .wire = 0x7FEFFFFFFFFFFFFF },
        .{ .in = 0xFFEFFFFFFFFFFFFF, .wire = 0xFFEFFFFFFFFFFFFF },
    };
}

/// How many of the probes, at the front of either table, are NaNs.
const nan_probes = 7;

const Out = std.ArrayList(u8);

fn put(out: *Out, arena: std.mem.Allocator, comptime T: type, bits: Bits(T)) !void {
    var le: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(Bits(T), &le, bits, .little);
    try out.appendSlice(arena, &le);
}

/// The `fixlen_word`: `(4 << 3) | 0` or `(8 << 3) | 1`.
fn word(comptime T: type) u8 {
    return if (T == f32) 0x20 else 0x41;
}

/// Field 1 with exactly these payload bits, built without the encoder.
fn scalar(arena: std.mem.Allocator, comptime T: type, bits: Bits(T)) ![]const u8 {
    var out: Out = .empty;
    try out.appendSlice(arena, &.{ 0x0A, word(T) });
    try put(&out, arena, T, bits);
    return out.items;
}

fn writeScalar(os: *sofab.OStream, comptime T: type, value: T) !void {
    if (T == f32) try os.writeFp32(1, value) else try os.writeFp64(1, value);
}

fn writeArray(os: *sofab.OStream, comptime T: type, data: []const T) !void {
    if (T == f32) try os.writeArrayFp32(1, data) else try os.writeArrayFp64(1, data);
}

fn checkScalars(comptime T: type) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (probes(T)) |p| {
        const want = try scalar(arena, T, p.wire);
        var buf: [32]u8 = undefined;
        var os = sofab.OStream.init(&buf);
        try writeScalar(&os, T, @bitCast(p.in));
        try testing.expectEqualSlices(u8, want, buf[0..os.bytesUsed()]);

        // The generic writer takes the payload as bytes and obeys the same rule.
        const raw = try scalar(arena, T, p.in);
        const subtype: sofab.FixlenType = if (T == f32) .fp32 else .fp64;
        os = sofab.OStream.init(&buf);
        try os.writeFixlen(1, raw[2..], subtype);
        try testing.expectEqualSlices(u8, want, buf[0..os.bytesUsed()]);

        // Both again through buffers smaller than the value, down to the smallest
        // one a sink-backed stream takes.
        for ([_]usize{ sofab.MIN_OUTPUT_BUFFER, 3, 7 }) |size| {
            var out: Out = .empty;
            var sink: Sink = .{ .out = &out, .arena = arena };
            os = try sofab.OStream.initFlushChecked(buf[0..size], 0, &sink, Sink.flush);
            try writeScalar(&os, T, @bitCast(p.in));
            try os.writeFixlen(1, raw[2..], subtype);
            _ = os.flush();
            try testing.expectEqualSlices(u8, want, out.items[0..want.len]);
            try testing.expectEqualSlices(u8, want, out.items[want.len..]);
        }
    }
}

test "every NaN scalar is written as the canonical one, any other value unchanged" {
    try checkScalars(f32);
    try checkScalars(f64);
}

const Sink = struct {
    out: *Out,
    arena: std.mem.Allocator,
    fn flush(ctx: ?*anyopaque, data: []const u8) void {
        const self: *Sink = @ptrCast(@alignCast(ctx.?));
        self.out.appendSlice(self.arena, data) catch @panic("OOM");
    }
};

/// `n` elements cycling through the probes, so NaNs meet ordinary values in every
/// block; and the same run with its NaNs taken out, which is the bulk-copy path.
fn checkArrays(comptime T: type) !void {
    const all = probes(T);
    for ([_]usize{ 0, 1, all.len, 63, 64, 65, 300 }) |n| {
        for ([_]usize{ 0, nan_probes }) |first| {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const data = try arena.alloc(T, n);
            var want: Out = .empty;
            try want.append(arena, 0x0D);
            if (n >= 0x80) try want.append(arena, @intCast(0x80 | (n & 0x7F)));
            try want.append(arena, @intCast(if (n >= 0x80) n >> 7 else n));
            try want.append(arena, word(T));
            for (data, 0..) |*d, i| {
                const p = all[first + i % (all.len - first)];
                d.* = @bitCast(p.in);
                try put(&want, arena, T, p.wire);
            }
            for ([_]usize{ sofab.MIN_OUTPUT_BUFFER, 7, 100, 4096 }) |size| {
                var out: Out = .empty;
                var sink: Sink = .{ .out = &out, .arena = arena };
                var os = try sofab.OStream.initFlushChecked(try arena.alloc(u8, size), 0, &sink, Sink.flush);
                try writeArray(&os, T, data);
                _ = os.flush();
                try testing.expectEqualSlices(u8, want.items, out.items);
            }
        }
    }
}

test "every NaN array element is written as the canonical one, its neighbours unchanged" {
    try checkArrays(f32);
    try checkArrays(f64);
}

/// One NaN among ordinary values, at every position of the array in turn: a check
/// that looks at several elements at once has to notice it in each of its lanes
/// and in the leftover elements behind the last full block. The encoder's largest
/// block is 256 `fp32`, with 512-bit vectors, so the lengths go past that; behind
/// the short ones they are picked to leave every size of remainder block.
fn checkLoneNan(comptime T: type) !void {
    const max = 511;
    const size = @sizeOf(T);
    const nan = probes(T)[2];
    for (1..max + 1) |n| {
        if (n > 68 and std.mem.indexOfScalar(usize, &.{ 127, 128, 129, 255, 256, 257, 300, max }, n) == null) continue;
        var data: [max]T = @splat(-1.5);
        var want: [max * size]u8 = undefined;
        for (0..n) |i| std.mem.writeInt(Bits(T), want[i * size ..][0..size], @bitCast(data[i]), .little);
        // Field header, element count, `fixlen_word`.
        const header: usize = if (n < 0x80) 3 else 4;
        for (0..n) |at| {
            data[at] = @bitCast(nan.in);
            std.mem.writeInt(Bits(T), want[at * size ..][0..size], nan.wire, .little);
            var out: [4 + max * size]u8 = undefined;
            var os = sofab.OStream.init(&out);
            try writeArray(&os, T, data[0..n]);
            try testing.expectEqualSlices(u8, want[0 .. n * size], out[header..os.bytesUsed()]);
            data[at] = -1.5;
            std.mem.writeInt(Bits(T), want[at * size ..][0..size], @bitCast(data[at]), .little);
        }
    }
}

test "a lone NaN is found at every position of an array" {
    try checkLoneNan(f32);
    try checkLoneNan(f64);
}

fn checkManyNans(comptime T: type) !void {
    const size = @sizeOf(T);
    var data: [300]T = undefined;
    var want: [300 * size]u8 = undefined;
    var out: [300 * size + 8]u8 = undefined;
    // Every `step`-th element from `first` on is a NaN, so long arrays change
    // between blocks with NaNs and blocks without at many places.
    for ([_]usize{ 1, 2, 3, 10, 17, 40, 100 }) |step| {
        for ([_]usize{ 0, 1, 15, 16, 63, 130 }) |first| {
            for (&data, 0..) |*d, i| {
                const nan = i >= first and (i - first) % step == 0;
                const bits = if (nan) probes(T)[i % nan_probes].in else probes(T)[nan_probes + i % nan_probes].in;
                d.* = @bitCast(bits);
                const wire = if (nan) probes(T)[0].wire else bits;
                std.mem.writeInt(Bits(T), want[i * size ..][0..size], wire, .little);
            }
            for (0..data.len + 1) |n| {
                var os = sofab.OStream.init(&out);
                try if (T == f32) os.writeArrayFp32(1, data[0..n]) else os.writeArrayFp64(1, data[0..n]);
                const header: usize = if (n < 128) 3 else 4;
                try testing.expectEqualSlices(u8, want[0 .. n * size], out[header..os.bytesUsed()]);
            }
        }
    }
}

test "arrays with many NaNs, at every length" {
    try checkManyNans(f32);
    try checkManyNans(f64);
}

fn checkDecode(comptime T: type) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inf: Bits(T) = @bitCast(std.math.inf(T));
    var array: Out = .empty;
    try array.appendSlice(arena, &.{ 0x0D, @intCast(probes(T).len), word(T) });
    for (probes(T)) |p| try put(&array, arena, T, p.in);

    for ([_]usize{ 1, 4096 }) |chunk| {
        var rec = common.Recorder.init(arena);
        for (probes(T)) |p| try feed(try scalar(arena, T, p.in), chunk, &rec);
        try feed(array.items, chunk, &rec);

        var i: usize = 0;
        for (rec.events.items) |e| {
            const got: Bits(T) = switch (e) {
                .fp32 => |x| if (T == f32) x.bits else unreachable,
                .fp64 => |x| if (T == f64) x.bits else unreachable,
                else => continue,
            };
            const p = probes(T)[i % probes(T).len];
            i += 1;
            if (p.in << 1 > inf << 1) {
                try testing.expect(std.math.isNan(@as(T, @bitCast(got))));
            } else {
                try testing.expectEqual(p.in, got);
            }
            var buf: [32]u8 = undefined;
            var os = sofab.OStream.init(&buf);
            try writeScalar(&os, T, @bitCast(got));
            try testing.expectEqualSlices(u8, try scalar(arena, T, p.wire), buf[0..os.bytesUsed()]);
        }
        try testing.expectEqual(2 * probes(T).len, i);
    }
}

fn feed(message: []const u8, chunk: usize, rec: *common.Recorder) !void {
    var is = sofab.IStream.init();
    var st: sofab.Status = .complete;
    var pos: usize = 0;
    while (pos < message.len) : (pos += chunk) {
        st = try is.feed(message[pos..@min(message.len, pos + chunk)], rec);
    }
    try testing.expectEqual(sofab.Status.complete, st);
}

test "every NaN pattern is accepted on decode and re-encodes canonically" {
    try checkDecode(f32);
    try checkDecode(f64);
}

test "the caller's float mode does not reach the encoder's NaN test" {
    @setFloatMode(.optimized);
    var buf: [64]u8 = undefined;
    inline for (.{ f32, f64 }) |T| {
        var bits: Bits(T) = probes(T)[2].in;
        std.mem.doNotOptimizeAway(&bits);
        const value: T = @bitCast(bits);
        var os = sofab.OStream.init(&buf);
        // `inline`, so its body lands in this very function.
        if (T == f32) try os.writeFp32(1, value) else try os.writeFp64(1, value);
        const got = std.mem.readInt(Bits(T), buf[2..][0..@sizeOf(T)], .little);
        try testing.expectEqual(probes(T)[2].wire, got);
    }
}
