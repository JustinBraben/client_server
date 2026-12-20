//! A chat client: `zig build run-client -- [name] [host] [port]`.
//!
//! Lines typed on stdin are sent to the server; `/quit` (or the end of stdin) leaves.
//! Like a game client, it runs a fixed tick: it polls the connection and handles the
//! lines that stdin's own task has read since the last tick.

const std = @import("std");
const Io = std.Io;
const chat = @import("protocol.zig");
const Net = chat.Net;

const tick_ms = 50;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const name = if (args.len > 1) args[1] else "player";
    const host = if (args.len > 2) args[2] else chat.default_host;
    const port = if (args.len > 3) try std.fmt.parseInt(u16, args[3], 10) else chat.default_port;

    std.debug.print("connecting to {s}:{d} as {s}...\n", .{ host, port, name });
    const address: Io.net.IpAddress = try .parse(host, port);
    const client = try Net.Client.connectUdp(gpa, io, address, .{ .name = name }, .{});

    var line_buffer: [64][]u8 = undefined;
    var lines: Io.Queue([]u8) = .init(&line_buffer);
    _ = try io.concurrent(readLines, .{ gpa, io, &lines });

    run(gpa, io, client, &lines) catch |err| std.debug.print("error: {t}\n", .{err});
    // leave cleanly (if still connected), then exit without waiting for the stdin task,
    // which may be blocked reading the console
    client.destroy();
    std.process.exit(0);
}

fn run(gpa: std.mem.Allocator, io: Io, client: *Net.Client, lines: *Io.Queue([]u8)) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.retain_capacity);
        for (try client.poll(arena.allocator())) |ev| switch (ev) {
            .connected => |id| std.debug.print("joined as {f}; type a message, /list or /quit\n", .{id}),
            .message => |msg| switch (msg) {
                .said => |s| std.debug.print("<{s}> {s}\n", .{ s.who, s.text }),
                .joined => |who| std.debug.print("* {s} joined\n", .{who}),
                .left => |l| std.debug.print("* {s} left ({s})\n", .{ l.who, l.why }),
                .info => |text| std.debug.print("{s}\n", .{text}),
            },
            .disconnected => |reason| {
                std.debug.print("disconnected: {t} {s}\n", .{ reason.kind, reason.message });
                return;
            },
        };

        var batch: [16][]u8 = undefined;
        const n = lines.getUncancelable(io, &batch, 0) catch blk: {
            // stdin ended
            client.disconnect();
            break :blk 0;
        };
        for (batch[0..n]) |line| {
            defer gpa.free(line);
            if (std.mem.eql(u8, line, "/quit")) {
                client.disconnect();
            } else if (line.len > 0) {
                client.send(.reliable, .{ .say = line }) catch |err| std.debug.print("can't send: {t}\n", .{err});
            }
        }
        client.flush();
        try io.sleep(.fromMilliseconds(tick_ms), .awake);
    }
}

fn readLines(gpa: std.mem.Allocator, io: Io, lines: *Io.Queue([]u8)) void {
    defer lines.close(io);
    var buffer: [1024]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buffer);
    const r = &stdin.interface;
    while (true) {
        const raw = r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = r.discardDelimiterInclusive('\n') catch return;
                continue;
            },
            error.ReadFailed => return,
        } orelse return;
        const line = gpa.dupe(u8, std.mem.trimEnd(u8, raw, "\r")) catch return;
        lines.putOne(io, line) catch {
            gpa.free(line);
            return;
        };
    }
}
