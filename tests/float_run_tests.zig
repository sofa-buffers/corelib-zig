//! Float arrays delivered in runs (`fp32Run` / `fp64Run`) and the two helpers
//! that store a run: `FixedArray.pushRun` and `arrays.putRun`.
//!
//! The expected bits are the ones the message was built from, and every message is
//! also fed in small chunks: what arrives must not depend on the chunking.

const std = @import("std");
const sofab = @import("sofab");
const testing = std.testing;

fn Bits(comptime T: type) type {
    return @Int(.unsigned, @bitSizeOf(T));
}

/// Bit pattern of element `i`: special values first, then arbitrary bits.
fn bitsAt(comptime T: type, i: usize) Bits(T) {
    const special: []const Bits(T) = if (T == f32)
        &.{ 0x80000000, 0x7F800000, 0xFF800000, 0xFF800001, 0x7FFFFFFF, 0x00000001, 0 }
    else
        &.{ 1 << 63, 0x7FF0000000000000, 0xFFF0000000000000, 0xFFF0000000000001, 0x7FFFFFFFFFFFFFFF, 1, 0 };
    if (i % 11 < special.len) return special[i % 11];
    return @truncate((@as(u64, i) + 1) *% 0x9E3779B97F4A7C15);
}

const Out = std.ArrayList(u8);

/// Field `id` as a float array of `n` elements that announces `count`, built
/// without the encoder.
fn array(out: *Out, a: std.mem.Allocator, comptime T: type, id: u8, count: usize, n: usize) !void {
    try out.append(a, id << 3 | 5);
    var c = count;
    while (c >= 0x80) : (c >>= 7) try out.append(a, @as(u8, @truncate(c)) | 0x80);
    try out.append(a, @truncate(c));
    try out.append(a, if (T == f32) 0x20 else 0x41);
    for (0..n) |i| {
        var le: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(Bits(T), &le, bitsAt(T, i), .little);
        try out.appendSlice(a, &le);
    }
}

/// The shape generated code has: field 1 has a capacity of 300, field 2 has no
/// bound but the receiver's, field 3 is a scalar.
fn Message(comptime T: type) type {
    return struct {
        const Self = @This();
        alloc: std.mem.Allocator,
        fixed: sofab.FixedArray(T, 300) = .{},
        dyn: []const T = &.{},
        scalar: T = 0,
        an: usize = 0,
        runs: usize = 0,
        empty_runs: usize = 0,
        singles: usize = 0,
        inv: bool = false,

        pub fn arrayBegin(self: *Self, id: sofab.Id, kind: sofab.ArrayKind, count: usize) void {
            if (kind != if (T == f32) sofab.ArrayKind.fp32 else sofab.ArrayKind.fp64) return;
            self.an = count;
            switch (id) {
                1 => self.fixed.clear(),
                2 => self.dyn = &.{},
                else => {},
            }
        }
        fn single(self: *Self, id: sofab.Id, v: T) void {
            self.singles += 1;
            if (id == 3) self.scalar = v;
        }
        fn run(self: *Self, id: sofab.Id, elems: []const [@sizeOf(T)]u8) void {
            self.runs += 1;
            if (elems.len == 0) self.empty_runs += 1;
            switch (id) {
                1 => self.fixed.pushRun(elems, &self.inv),
                2 => sofab.arrays.putRun(T, &self.dyn, self.alloc, self.an, elems),
                else => {},
            }
        }
        pub const fp32 = if (T == f32) single else wrong32;
        pub const fp64 = if (T == f64) single else wrong64;
        pub const fp32Run = if (T == f32) run else wrongRun32;
        pub const fp64Run = if (T == f64) run else wrongRun64;
        fn wrong32(_: *Self, _: sofab.Id, _: f32) void {}
        fn wrong64(_: *Self, _: sofab.Id, _: f64) void {}
        fn wrongRun32(_: *Self, _: sofab.Id, _: []const [4]u8) void {}
        fn wrongRun64(_: *Self, _: sofab.Id, _: []const [8]u8) void {}
    };
}

fn feed(wire: []const u8, chunk: usize, visitor: anytype) !sofab.Status {
    var is = sofab.IStream.init();
    var st: sofab.Status = .complete;
    var rest = wire;
    while (rest.len > 0) {
        const n = @min(chunk, rest.len);
        // A copy of its own, so that a run kept past its callback is caught.
        const own = try testing.allocator.dupe(u8, rest[0..n]);
        defer testing.allocator.free(own);
        st = try is.feed(own, visitor);
        @memset(own, 0xEE);
        rest = rest[n..];
    }
    return st;
}

fn expectBits(comptime T: type, n: usize, got: []const T) !void {
    try testing.expectEqual(n, got.len);
    for (got, 0..) |v, i| try testing.expectEqual(bitsAt(T, i), @as(Bits(T), @bitCast(v)));
}

test "a float array arrives complete and bit for bit, however it is chunked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ f32, f64 }) |T| {
        for ([_]usize{ 0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 33, 64, 127, 128, 300 }) |n| {
            _ = arena.reset(.retain_capacity);
            var wire: Out = .empty;
            try array(&wire, a, T, 1, n, n);
            try array(&wire, a, T, 2, n, n);
            // A scalar behind the arrays: the cursor has to be exactly there.
            try wire.appendSlice(a, &.{ 3 << 3 | 2, if (T == f32) 0x20 else 0x41 });
            try wire.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(Bits(T), bitsAt(T, 3))));

            for ([_]usize{ 1, 2, 3, 5, 7, 8, 13, 64, 65, 200, wire.items.len }) |chunk| {
                var m: Message(T) = .{ .alloc = a };
                try testing.expectEqual(sofab.Status.complete, try feed(wire.items, chunk, &m));
                try expectBits(T, n, m.fixed.slice());
                try expectBits(T, n, m.dyn);
                try testing.expectEqual(bitsAt(T, 3), @as(Bits(T), @bitCast(m.scalar)));
                try testing.expectEqual(1, m.singles);
                try testing.expectEqual(0, m.empty_runs);
                try testing.expect(!m.inv);
                if (chunk == wire.items.len) try testing.expectEqual(@as(usize, if (n == 0) 0 else 2), m.runs);
            }
        }
    }
}

test "without a run callback the elements arrive one by one, in order" {
    inline for (.{ f32, f64 }) |T| {
        const Each = struct {
            n: usize = 0,
            bad: usize = 0,
            fn one(self: *@This(), id: sofab.Id, v: T) void {
                if (id != 2 or @as(Bits(T), @bitCast(v)) != bitsAt(T, self.n)) self.bad += 1;
                self.n += 1;
            }
            fn other(_: *@This(), _: sofab.Id, _: if (T == f32) f64 else f32) void {}
            pub const fp32 = if (T == f32) one else other;
            pub const fp64 = if (T == f64) one else other;
        };
        var wire: Out = .empty;
        defer wire.deinit(testing.allocator);
        try array(&wire, testing.allocator, T, 2, 70, 70);
        for ([_]usize{ 1, 3, 9, wire.items.len }) |chunk| {
            var v: Each = .{};
            try testing.expectEqual(sofab.Status.complete, try feed(wire.items, chunk, &v));
            try testing.expectEqual(70, v.n);
            try testing.expectEqual(0, v.bad);
        }
    }
}

test "a run inside a skipped sequence is not delivered, and the field after it is" {
    // No `sequenceBegin`, so sequence 4 is skipped as a whole.
    var wire: Out = .empty;
    defer wire.deinit(testing.allocator);
    try wire.append(testing.allocator, 4 << 3 | 6);
    try array(&wire, testing.allocator, f32, 1, 40, 40);
    try wire.append(testing.allocator, 7);
    try array(&wire, testing.allocator, f32, 1, 6, 6);
    for ([_]usize{ 1, 5, wire.items.len }) |chunk| {
        var m: Message(f32) = .{ .alloc = testing.failing_allocator };
        try testing.expectEqual(sofab.Status.complete, try feed(wire.items, chunk, &m));
        try expectBits(f32, 6, m.fixed.slice());
    }
}

test "a truncated array is INCOMPLETE and shows only the elements that arrived" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    inline for (.{ f32, f64 }) |T| {
        for ([_]u8{ 1, 2 }) |id| {
            var wire: Out = .empty;
            try array(&wire, arena.allocator(), T, id, 100, 40);
            // Ends inside element 39.
            const cut = wire.items[0 .. wire.items.len - 1];
            for ([_]usize{ 1, 6, cut.len }) |chunk| {
                var m: Message(T) = .{ .alloc = arena.allocator() };
                try testing.expectEqual(sofab.Status.incomplete, try feed(cut, chunk, &m));
                try expectBits(T, 39, if (id == 1) m.fixed.slice() else m.dyn);
            }
        }
    }
}

test "pushRun flags a run past the capacity and stores no element beyond it" {
    inline for (.{ f32, f64 }) |T| {
        const A = sofab.FixedArray(T, 4);
        const size = @sizeOf(T);
        var run: [6][size]u8 = undefined;
        for (&run, 0..) |*e, i| std.mem.writeInt(Bits(T), e, bitsAt(T, i), .little);
        // The guard behind the array must stay as it is.
        var s: struct { a: A = .{}, guard: [4]T = @splat(1.5) } = .{};
        var inv = false;
        s.a.pushRun(run[0..3], &inv);
        s.a.pushRun(run[3..4], &inv);
        try expectBits(T, 4, s.a.slice());
        try testing.expect(!inv);
        s.a.pushRun(run[4..6], &inv);
        try testing.expect(inv);
        try expectBits(T, 4, s.a.slice());

        s.a.clear();
        inv = false;
        s.a.pushRun(&run, &inv);
        try testing.expect(inv);
        try expectBits(T, 4, s.a.slice());
        for (s.guard) |g| try testing.expectEqual(1.5, g);
    }
}

test "putRun allocates the announced count once and drops what lies past it" {
    inline for (.{ f32, f64 }) |T| {
        var run: [8][@sizeOf(T)]u8 = undefined;
        for (&run, 0..) |*e, i| std.mem.writeInt(Bits(T), e, bitsAt(T, i), .little);
        var room: [8 * 8]u8 align(8) = undefined;
        // Exactly enough for the six elements: a second allocation would fail.
        var fba = std.heap.FixedBufferAllocator.init(room[0 .. 6 * @sizeOf(T)]);
        var s: []const T = &.{};
        sofab.arrays.putRun(T, &s, fba.allocator(), 6, run[0..2]);
        try expectBits(T, 2, s);
        sofab.arrays.putRun(T, &s, fba.allocator(), 6, run[2..5]);
        try expectBits(T, 5, s);
        sofab.arrays.putRun(T, &s, fba.allocator(), 6, run[5..8]);
        try expectBits(T, 6, s);
        sofab.arrays.putRun(T, &s, fba.allocator(), 6, run[0..1]);
        try expectBits(T, 6, s);
        // A refused header leaves the count at 0: nothing is stored, and the
        // value the field had stays.
        sofab.arrays.putRun(T, &s, fba.allocator(), 0, run[0..1]);
        try expectBits(T, 6, s);
    }
}

test "putRun leaves the destination empty when the allocation fails" {
    var run: [3][4]u8 = @splat(@splat(0));
    var s: []const f32 = &.{};
    sofab.arrays.putRun(f32, &s, testing.failing_allocator, 3, &run);
    try testing.expectEqual(0, s.len);
}

test "reserveRunRow bounds the row and its count, and leaves the row empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const idx: sofab.arrays.Bound = .{ .schema = 3 };
    const cnt: sofab.arrays.Bound = .{ .receiver = 4 };
    const run: [4][4]u8 = @splat(@bitCast(std.mem.nativeToLittle(u32, @bitCast(@as(f32, 2.5)))));
    var rows: []const []const f32 = &.{};
    try sofab.arrays.reserveRunRow(f32, idx, cnt, a, &rows, 1, 4);
    try testing.expectEqual(2, rows.len);
    sofab.arrays.putRun(f32, sofab.arrays.at(rows, 1), a, 4, &run);
    try testing.expectEqualSlices(f32, &.{ 2.5, 2.5, 2.5, 2.5 }, rows[1]);
    // The index is decided before the count.
    try testing.expectError(error.InvalidMessage, sofab.arrays.reserveRunRow(f32, idx, cnt, a, &rows, 3, 5));
    try testing.expectError(error.LimitExceeded, sofab.arrays.reserveRunRow(f32, idx, cnt, a, &rows, 2, 5));
    try testing.expectEqual(2, rows.len);
    // The same row again starts over.
    try sofab.arrays.reserveRunRow(f32, idx, cnt, a, &rows, 1, 1);
    try testing.expectEqual(0, rows[1].len);
}
