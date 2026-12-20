//! The smallest use of the library: an echo server and a client over TCP, in one
//! process. `zig build run-echo`.

const std = @import("std");
const cs = @import("client_server");

const Net = cs.Protocol(.{
    .id = "ECHO".*,
    .version = 1,
    .ClientMsg = union(enum) {
        ping,
        echo: []const u8,
    },
    .ServerMsg = union(enum) {
        pong,
        echo: []const u8,
    },
});

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const server = try Net.Server.create(gpa, io, .{});
    defer server.destroy();
    // port 0: let the system pick a free one
    try server.listenTcp(try .parseIp4("127.0.0.1", 0));
    const address = server.tcpAddress().?;
    std.debug.print("server listening on port {d}\n", .{address.getPort()});

    const client = try Net.Client.connectTcp(gpa, io, address, {}, .{});
    defer client.destroy();

    const requests = [_]Net.ClientMsg{
        .ping,
        .{ .echo = "Hello from Zig client!" },
        .{ .echo = "Cross-platform: Windows & macOS" },
    };
    var sent: usize = 0;
    var answered: usize = 0;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (answered < requests.len) {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();

        for (try server.poll(a)) |ev| switch (ev.kind) {
            .join_request => server.accept(ev.client),
            .message => |msg| switch (msg) {
                .ping => try server.send(ev.client, .pong),
                .echo => |text| try server.send(ev.client, .{ .echo = text }),
            },
            .disconnected => {},
        };

        for (try client.poll(a)) |ev| switch (ev) {
            .connected => |id| std.debug.print("connected as {f}\n", .{id}),
            .message => |msg| {
                switch (msg) {
                    .pong => std.debug.print("< pong\n", .{}),
                    .echo => |text| std.debug.print("< echo: {s}\n", .{text}),
                }
                answered += 1;
            },
            .disconnected => |reason| return std.debug.print("disconnected: {t}\n", .{reason.kind}),
        };

        // one request at a time, once the last one is answered
        if (client.state == .connected and sent == answered and sent < requests.len) {
            switch (requests[sent]) {
                .ping => std.debug.print("> ping\n", .{}),
                .echo => |text| std.debug.print("> echo {s}\n", .{text}),
            }
            try client.send(requests[sent]);
            sent += 1;
        }
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    std.debug.print("session complete\n", .{});

    // leave, ticking the server too so it sees us go (`destroy` would otherwise wait
    // for an answer from a server nobody is polling)
    client.disconnect();
    while (client.state != .closed) {
        _ = arena.reset(.retain_capacity);
        _ = try server.poll(arena.allocator());
        _ = try client.poll(arena.allocator());
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}
