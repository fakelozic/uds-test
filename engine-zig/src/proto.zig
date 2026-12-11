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

test "hex16 pads to 16 digits" {
    var out: [16]u8 = undefined;
    hex16(0xab, &out);
    try std.testing.expectEqualStrings("00000000000000ab", &out);
}
