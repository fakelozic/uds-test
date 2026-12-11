//! Zig engine: a Unix domain socket server that speaks the same protocol as
//! the Rust engine (see the README).
//!
//! Each message is a 4-byte little-endian length followed by that many bytes.
//! The reply is framed the same way and holds `PROCESSED: [<UPPERCASED>]`.

const std = @import("std");
const Io = std.Io;

const default_socket_path = "/tmp/zig_engine.sock";

/// Largest request the engine accepts. Bigger frames close the connection.
pub const max_payload = 64 * 1024;

const reply_prefix = "PROCESSED: [";
const reply_suffix = "]";

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const socket_path = if (args.len > 1) args[1] else default_socket_path;

    // Remove a socket file left over from an earlier run.
    Io.Dir.cwd().deleteFile(io, socket_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    const address = try Io.net.UnixAddress.init(socket_path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    var out_buf: [256]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    try stdout.interface.print("Zig engine listening on UDS: {s}\n", .{socket_path});
    try stdout.interface.flush();

    while (true) {
        const stream = server.accept(io) catch |err| {
            std.debug.print("accept failed: {t}\n", .{err});
            continue;
        };
        // One thread per connection, like the Rust engine's task per connection.
        const thread = std.Thread.spawn(.{}, serveConnection, .{ io, stream }) catch |err| {
            std.debug.print("spawn failed: {t}\n", .{err});
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

fn serveConnection(io: Io, stream: Io.net.Stream) void {
    defer stream.close(io);

    var read_buf: [max_payload + 4]u8 = undefined;
    var write_buf: [max_payload + reply_prefix.len + reply_suffix.len + 4]u8 = undefined;
    var sr = stream.reader(io, &read_buf);
    var sw = stream.writer(io, &write_buf);

    handle(&sr.interface, &sw.interface) catch |err| switch (err) {
        // The client hung up between messages: the normal way a connection ends.
        error.EndOfStream => {},
        else => std.debug.print("connection closed: {t}\n", .{err}),
    };
}

const HandleError = Io.Reader.Error || Io.Writer.Error || error{PayloadTooLarge};

/// Answers framed requests until the reader runs out.
fn handle(r: *Io.Reader, w: *Io.Writer) HandleError!void {
    while (true) {
        const len = try r.takeInt(u32, .little);
        if (len > max_payload) return error.PayloadTooLarge;
        const payload = try r.take(len);

        try w.writeInt(u32, @intCast(reply_prefix.len + payload.len + reply_suffix.len), .little);
        try w.writeAll(reply_prefix);
        // Uppercase straight into the writer's buffer: no extra copy.
        const dest = try w.writableSlice(payload.len);
        _ = std.ascii.upperString(dest, payload);
        try w.writeAll(reply_suffix);
        try w.flush();
    }
}

inline fn frame(comptime s: []const u8) []const u8 {
    return comptime std.mem.toBytes(std.mem.nativeToLittle(u32, s.len)) ++ s;
}

test "handle answers each framed request in order" {
    const input = frame("hi there") ++ frame("zig");
    var r: Io.Reader = .fixed(input);
    var out: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&out);

    try std.testing.expectError(error.EndOfStream, handle(&r, &w));
    try std.testing.expectEqualSlices(
        u8,
        frame("PROCESSED: [HI THERE]") ++ frame("PROCESSED: [ZIG]"),
        w.buffered(),
    );
}

test "handle rejects a frame over the limit" {
    const input = std.mem.toBytes(std.mem.nativeToLittle(u32, max_payload + 1));
    var r: Io.Reader = .fixed(&input);
    var out: [16]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try std.testing.expectError(error.PayloadTooLarge, handle(&r, &w));
}

test "handle copes with a frame split across reads" {
    const input = frame("split me");
    var buf: [64]u8 = undefined;
    var tr: std.testing.Reader = .init(&buf, &.{.{ .buffer = input }});
    tr.artificial_limit = .limited(1);
    var out: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try std.testing.expectError(error.EndOfStream, handle(&tr.interface, &w));
    try std.testing.expectEqualSlices(u8, frame("PROCESSED: [SPLIT ME]"), w.buffered());
}
