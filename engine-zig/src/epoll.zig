//! Event-driven Zig engine: the same idea as tokio, without a runtime.
//!
//! One worker thread per CPU the process may run on (like tokio's default),
//! each with its own epoll instance. The main thread accepts connections and
//! hands them to the workers in turn; a worker then serves all its
//! connections with non-blocking reads and writes, so a thousand clients need
//! a handful of threads instead of a thousand.
//!
//! Same protocol as `main.zig`: a 4-byte little-endian length, then the bytes;
//! replies are `PROCESSED: [<UPPERCASED>] <16-hex work hash>` framed the same way.

const std = @import("std");
const linux = std.os.linux;
const proto = @import("proto.zig");

const default_socket_path = "/tmp/zig_epoll_engine.sock";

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

    // One worker per CPU this process may run on (honours taskset / cgroups).
    const n_workers = std.Thread.getCpuCount() catch 1;
    const workers = try init.arena.allocator().alloc(linux.fd_t, n_workers);
    for (workers) |*ep| {
        ep.* = @intCast(try check("epoll_create1", linux.epoll_create1(linux.EPOLL.CLOEXEC)));
        const thread = try std.Thread.spawn(.{}, workerLoop, .{ep.*});
        thread.detach();
    }

    var out_buf: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &out_buf);
    try stdout.interface.print("Zig epoll engine listening on UDS: {s} ({d} workers)\n", .{ path, n_workers });
    try stdout.interface.flush();

    var next: usize = 0;
    while (true) {
        const rc = linux.accept4(listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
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

        // Hand the connection to the next worker. Its epoll owns it from here on.
        var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .ptr = @intFromPtr(conn) } };
        switch (linux.errno(linux.epoll_ctl(workers[next], linux.EPOLL.CTL_ADD, fd, &ev))) {
            .SUCCESS => {},
            else => |e| {
                std.debug.print("epoll_ctl failed: {t}\n", .{e});
                _ = linux.close(fd);
                std.heap.page_allocator.destroy(conn);
            },
        }
        next = (next + 1) % workers.len;
    }
}

fn workerLoop(ep: linux.fd_t) void {
    var events: [64]linux.epoll_event = undefined;
    while (true) {
        const rc = linux.epoll_wait(ep, &events, events.len, -1);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => |e| {
                std.debug.print("epoll_wait failed: {t}\n", .{e});
                return;
            },
        }
        for (events[0..rc]) |ev| {
            const conn: *Conn = @ptrFromInt(ev.data.ptr);
            if (!conn.onEvent(ep, ev.events)) conn.close();
        }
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
    /// Unread request bytes are `in[in_start..in_end]`.
    in_start: usize = 0,
    in_end: usize = 0,
    /// Reply bytes not yet sent are `out[out_start..out_end]`.
    out_start: usize = 0,
    out_end: usize = 0,
    /// Waiting for the socket to take the rest of a reply (EPOLLOUT armed).
    want_write: bool = false,
    in: [4 + max_payload]u8 = undefined,
    out: [4 + reply_prefix.len + max_payload + 2 + 16]u8 = undefined,

    /// Handles one epoll event. Returns false when the connection should close.
    fn onEvent(c: *Conn, ep: linux.fd_t, events: u32) bool {
        if (c.want_write) {
            if (events & (linux.EPOLL.OUT | linux.EPOLL.ERR | linux.EPOLL.HUP) == 0) return true;
            switch (c.flush()) {
                .done => {},
                .blocked => return true,
                .failed => return false,
            }
            c.want_write = false;
            if (!c.arm(ep, linux.EPOLL.IN)) return false;
            // Requests may have queued up while we waited to write.
            return c.process(ep);
        }

        // Readable (or hung up): one read per event keeps the workers fair
        // across connections; level-triggered epoll calls again if more is waiting.
        if (c.in_start > 0 and c.in_start == c.in_end) {
            c.in_start = 0;
            c.in_end = 0;
        }
        if (c.in_end == c.in.len) { // room only at the front: move the partial frame there
            const rest = c.in_end - c.in_start;
            std.mem.copyForwards(u8, c.in[0..rest], c.in[c.in_start..c.in_end]);
            c.in_start = 0;
            c.in_end = rest;
        }
        while (true) {
            const rc = linux.read(c.fd, c.in[c.in_end..].ptr, c.in.len - c.in_end);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) {
                        // Hung up. Normal between messages; otherwise a frame was cut short.
                        if (c.in_end != c.in_start) std.debug.print("connection closed: unexpected EOF\n", .{});
                        return false;
                    }
                    c.in_end += rc;
                    break;
                },
                .INTR => continue,
                .AGAIN => return true,
                else => |e| {
                    std.debug.print("connection closed: read: {t}\n", .{e});
                    return false;
                },
            }
        }
        return c.process(ep);
    }

    /// Answers every complete request in the buffer, stopping if the socket can't take a reply yet.
    fn process(c: *Conn, ep: linux.fd_t) bool {
        while (c.in_end - c.in_start >= 4) {
            const len = std.mem.readInt(u32, c.in[c.in_start..][0..4], .little);
            if (len > max_payload) {
                std.debug.print("connection closed: payload of {d} bytes is over the {d}-byte limit\n", .{ len, max_payload });
                return false;
            }
            if (c.in_end - c.in_start < 4 + @as(usize, len)) {
                // Incomplete frame: make sure the rest will fit behind it.
                if (c.in_start + 4 + @as(usize, len) > c.in.len) {
                    const rest = c.in_end - c.in_start;
                    std.mem.copyForwards(u8, c.in[0..rest], c.in[c.in_start..c.in_end]);
                    c.in_start = 0;
                    c.in_end = rest;
                }
                return true;
            }
            const payload = c.in[c.in_start + 4 ..][0..len];

            const reply_len = reply_prefix.len + len + 2 + 16;
            std.mem.writeInt(u32, c.out[0..4], @intCast(reply_len), .little);
            @memcpy(c.out[4..][0..reply_prefix.len], reply_prefix);
            const tail = c.out[4 + reply_prefix.len ..];
            proto.upper(tail[0..len], payload);
            tail[len] = ']';
            tail[len + 1] = ' ';
            proto.hex16(proto.workHash(payload), tail[len + 2 ..][0..16]);
            c.in_start += 4 + @as(usize, len);
            c.out_start = 0;
            c.out_end = 4 + reply_len;

            switch (c.flush()) {
                .done => {},
                .blocked => {
                    c.want_write = true;
                    return c.arm(ep, linux.EPOLL.OUT);
                },
                .failed => return false,
            }
        }
        return true;
    }

    const Flush = enum { done, blocked, failed };

    fn flush(c: *Conn) Flush {
        while (c.out_start < c.out_end) {
            const rest = c.out[c.out_start..c.out_end];
            const rc = linux.sendto(c.fd, rest.ptr, rest.len, linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => c.out_start += rc,
                .INTR => {},
                .AGAIN => return .blocked,
                else => |e| {
                    std.debug.print("connection closed: send: {t}\n", .{e});
                    return .failed;
                },
            }
        }
        return .done;
    }

    /// Switches which event the worker waits for on this connection.
    fn arm(c: *Conn, ep: linux.fd_t, events: u32) bool {
        var ev: linux.epoll_event = .{ .events = events, .data = .{ .ptr = @intFromPtr(c) } };
        return switch (linux.errno(linux.epoll_ctl(ep, linux.EPOLL.CTL_MOD, c.fd, &ev))) {
            .SUCCESS => true,
            else => |e| blk: {
                std.debug.print("connection closed: epoll_ctl: {t}\n", .{e});
                break :blk false;
            },
        };
    }

    /// Closing the descriptor also removes it from the worker's epoll.
    fn close(c: *Conn) void {
        _ = linux.close(c.fd);
        std.heap.page_allocator.destroy(c);
    }
};
