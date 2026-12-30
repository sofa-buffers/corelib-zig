//! Float-array elements between their wire bytes and memory (internal).

const std = @import("std");
const builtin = @import("builtin");

/// The unsigned integer that holds the bits of the float type `T`.
pub fn Bits(comptime T: type) type {
    return switch (T) {
        f32 => u32,
        f64 => u64,
        else => @compileError("no wire format for " ++ @typeName(T)),
    };
}

/// Store the elements of `run`, each given as its little-endian wire bytes, at
/// `dst`. Every value keeps its exact bits. The caller guarantees the room, and
/// that `run` does not lie in it.
pub inline fn load(comptime T: type, dst: [*]T, run: []const [@sizeOf(T)]u8) void {
    if (comptime builtin.cpu.arch.endian() == .little) {
        @memcpy(@as([*][@sizeOf(T)]u8, @ptrCast(dst))[0..run.len], run);
    } else {
        for (run, dst) |*wire, *slot| slot.* = @bitCast(std.mem.readInt(Bits(T), wire, .little));
    }
}

test "load keeps every bit, from any alignment" {
    inline for (.{ f32, f64 }) |T| {
        const size = @sizeOf(T);
        var wire: [1 + 40 * size]u8 = undefined;
        for (&wire, 0..) |*b, i| b.* = @truncate(i *% 151);
        // Exponent bits all set: a signaling NaN with a payload.
        std.mem.writeInt(Bits(T), wire[1..][0..size], if (T == f32) 0xFF80_1234 else 0xFFF0_0000_1234_5678, .little);
        const run: [*]const [size]u8 = @ptrCast(wire[1..]);
        for (0..41) |n| {
            var got: [41]T = @splat(7.0);
            load(T, &got, run[0..n]);
            for (got[0..n], run[0..n]) |v, *w| {
                try std.testing.expectEqual(std.mem.readInt(Bits(T), w, .little), @as(Bits(T), @bitCast(v)));
            }
            for (got[n..]) |v| try std.testing.expectEqual(7.0, v);
        }
    }
}
