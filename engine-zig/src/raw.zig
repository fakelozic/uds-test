//! Zig engine without `std.Io`: raw Linux system calls (`std.os.linux`) and
//! one thread per connection, written the same way as the C engine. It exists
//! to measure what the `std.Io` layer costs. Same protocol as `main.zig`:
//! a 4-byte little-endian length, then the bytes; replies are
//! `PROCESSED: [<UPPERCASED>] <16-hex work hash>` framed the same way.

const std = @import("std");
const linux = std.os.linux;
const proto = @import("proto.zig");

const default_socket_path = "/tmp/zig_raw_engine.sock";

/// Largest request the engine accepts. Bigger frames close the connection.
const max_payload = 64 * 1024;

const reply_prefix = "PROCESSED: [";

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const path: [:0]const u8 = if (args.len > 1) args[1] else default_socket_path;

    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);

    // Remove a socket file left over from an earlier run.
    switch (linux.errno(linux.unlink(path))) {
        .SUCCESS, .NOENT => {},
        else => |e| return fail("unlink", e),
    }

    const listener: linux.fd_t = @intCast(try check("socket", linux.socket(
        linux.AF.UNIX,
        linux.SOCK.STREAM | linux.SOCK.CLOEXEC,
        0,
    )));
    _ = try check("bind", linux.bind(listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)));
    _ = try check("listen", linux.listen(listener, 4096));

    var out_buf: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &out_buf);
    try stdout.interface.print("Zig raw engine listening on UDS: {s}\n", .{path});
    try stdout.interface.flush();

    while (true) {
        const rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => |e| {
                std.debug.print("accept failed: {t}\n", .{e});
                continue;
            },
        }
        const fd: linux.fd_t = @intCast(rc);
        const conn = std.heap.page_allocator.create(Conn) catch {
            _ = linux.close(fd);
            continue;
        };
        conn.* = .{ .fd = fd };
        const thread = std.Thread.spawn(.{}, Conn.serve, .{conn}) catch |err| {
            std.debug.print("spawn failed: {t}\n", .{err});
            _ = linux.close(fd);
            std.heap.page_allocator.destroy(conn);
            continue;
        };
        thread.detach();
    }
}

fn check(what: []const u8, rc: usize) error{Syscall}!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        else => |e| fail(what, e),
    };
}

fn fail(what: []const u8, e: linux.E) error{Syscall} {
    std.debug.print("{s} failed: {t}\n", .{ what, e });
    return error.Syscall;
}

const Conn = struct {
    fd: linux.fd_t,
    /// Unread bytes are `in[start..end]`.
    start: usize = 0,
    end: usize = 0,
    in: [4 + max_payload]u8 = undefined,
    out: [4 + reply_prefix.len + max_payload + 2 + 16]u8 = undefined,

    const Fill = enum { ok, eof, err };

    fn serve(c: *Conn) void {
        defer {
            _ = linux.close(c.fd);
            std.heap.page_allocator.destroy(c);
        }
        while (true) {
            var r = c.fill(4);
            if (r == .eof and c.end == c.start) return; // hung up between messages: normal end
            if (r != .ok) return report(r);

            const len = std.mem.readInt(u32, c.in[c.start..][0..4], .little);
            if (len > max_payload) {
                std.debug.print("connection closed: payload of {d} bytes is over the {d}-byte limit\n", .{ len, max_payload });
                return;
            }
            r = c.fill(4 + @as(usize, len));
            if (r != .ok) return report(r);
            const payload = c.in[c.start + 4 ..][0..len];

            const reply_len = reply_prefix.len + len + 2 + 16;
            std.mem.writeInt(u32, c.out[0..4], @intCast(reply_len), .little);
            @memcpy(c.out[4..][0..reply_prefix.len], reply_prefix);
            const tail = c.out[4 + reply_prefix.len ..];
            _ = std.ascii.upperString(tail[0..len], payload);
            tail[len] = ']';
            tail[len + 1] = ' ';
            proto.hex16(proto.workHash(payload), tail[len + 2 ..][0..16]);
            c.start += 4 + @as(usize, len);

            if (!c.sendAll(c.out[0 .. 4 + reply_len])) return;
        }
    }

    /// Makes sure at least `n` unread bytes are buffered, reading from the socket as needed.
    fn fill(c: *Conn, n: usize) Fill {
        while (c.end - c.start < n) {
            if (c.start + n > c.in.len) { // not enough room left: move the rest to the front
                const rest = c.end - c.start;
                std.mem.copyForwards(u8, c.in[0..rest], c.in[c.start..c.end]);
                c.start = 0;
                c.end = rest;
            }
            const rc = linux.read(c.fd, c.in[c.end..].ptr, c.in.len - c.end);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return .eof;
                    c.end += rc;
                },
                .INTR => {},
                else => |e| {
                    std.debug.print("connection closed: read: {t}\n", .{e});
                    return .err;
                },
            }
        }
        return .ok;
    }

    fn sendAll(c: *Conn, bytes: []const u8) bool {
        var rest = bytes;
        while (rest.len > 0) {
            const rc = linux.sendto(c.fd, rest.ptr, rest.len, linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => rest = rest[rc..],
                .INTR => {},
                else => |e| {
                    std.debug.print("connection closed: send: {t}\n", .{e});
                    return false;
                },
            }
        }
        return true;
    }

    fn report(r: Fill) void {
        if (r == .eof) std.debug.print("connection closed: unexpected EOF\n", .{});
    }
};
