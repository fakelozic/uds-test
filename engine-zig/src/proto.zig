//! The per-message work every engine does (see the README's "Protocol").

const std = @import("std");

/// How many times the hash runs over the payload: the "CPU work" knob.
pub const work_rounds = 4;

/// 64-bit FNV-1a over `payload`, `work_rounds` times in a row (the hash keeps
/// running from one round to the next, so no round can be skipped).
pub fn workHash(payload: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (0..work_rounds) |_| {
        for (payload) |b| {
            h ^= b;
            h *%= 0x100000001b3;
        }
    }
    return h;
}

/// ASCII uppercase of `src` into `dst` (same result as `std.ascii.upperString`).
///
/// Written with explicit SIMD because Zig 0.16 and 0.17 turn off LLVM's loop
/// vectorizer (to dodge an LLVM miscompile; see the 0.17.0 release notes,
/// "Loop Vectorization Disabled"). A plain byte loop, `std.ascii.upperString`
/// included, then runs one byte at a time: about 10x slower than this, and
/// slower than the same loop in C or Rust, whose compilers vectorize it.
pub fn upper(dst: []u8, src: []const u8) void {
    std.debug.assert(dst.len >= src.len);
    const n = std.simd.suggestVectorLength(u8) orelse 16;
    const V = @Vector(n, u8);
    var i: usize = 0;
    while (i + n <= src.len) : (i += n) {
        const v: V = src[i..][0..n].*;
        const is_lower = (v -% @as(V, @splat('a'))) < @as(V, @splat(26));
        dst[i..][0..n].* = @select(u8, is_lower, v -% @as(V, @splat(32)), v);
    }
    for (dst[i..src.len], src[i..]) |*d, c| d.* = std.ascii.toUpper(c);
}

/// Writes `h` as 16 lowercase hex digits.
pub fn hex16(h: u64, out: *[16]u8) void {
    const digits = "0123456789abcdef";
    var v = h;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        out[i] = digits[@as(usize, @intCast(v & 0xf))];
        v >>= 4;
    }
}

test "workHash matches FNV-1a of the payload repeated work_rounds times" {
    // Reference: FNV-1a 64 of "abcabcabcabc" (the payload "abc", 4 rounds).
    var expected: u64 = 0xcbf29ce484222325;
    for ("abcabcabcabc") |b| {
        expected ^= b;
        expected *%= 0x100000001b3;
    }
    try std.testing.expectEqual(expected, workHash("abc"));
    try std.testing.expectEqual(@as(u64, 0xcbf29ce484222325), workHash(""));
}

test "upper matches std.ascii.upperString for every byte value and length" {
    // All 256 byte values, at every length and offset that crosses a vector boundary.
    var src: [256 + 64]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @truncate(i *% 7);
    for (0..src.len) |len| {
        for (0..3) |off| {
            if (off + len > src.len) continue;
            const s = src[off..][0..len];
            var got: [src.len]u8 = undefined;
            var want: [src.len]u8 = undefined;
            upper(&got, s);
            _ = std.ascii.upperString(&want, s);
            try std.testing.expectEqualSlices(u8, want[0..len], got[0..len]);
        }
    }
}

test "hex16 pads to 16 digits" {
    var out: [16]u8 = undefined;
    hex16(0xab, &out);
    try std.testing.expectEqualStrings("00000000000000ab", &out);
}
