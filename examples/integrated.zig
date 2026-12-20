//! Single-player the way Minecraft does it: the game runs its own server in-process
//! and plays through a loopback client, so it has one code path, the same one a
//! dedicated server and a remote player use. `zig build run-integrated`.
//!
//! The server is the authority: the client only sends what the player pressed, and
//! shows where the server says it is. Pass `--lan` to also accept TCP players on port
//! 7777, as "Open to LAN" would.

const std = @import("std");
const cs = @import("client_server");

const Input = struct {
    /// -1, 0 or 1 on each axis
    dx: i8,
    dz: i8,
};

const Net = cs.Protocol(.{
    .id = "DEMO".*,
    .version = 1,
    .Join = struct { name: []const u8 },
    .ClientMsg = union(enum) { input: Input },
    .ServerMsg = union(enum) {
        position: struct { tick: u32, x: f32, z: f32 },
    },
});

const tick_ms = 50;
const speed = 4.0; // blocks per second
const ticks = 40;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const lan = args.len > 1 and std.mem.eql(u8, args[1], "--lan");

    // the game's server half
    const server = try Net.Server.create(gpa, io, .{});
    defer server.destroy();
    if (lan) {
        try server.listenTcp(try .parseIp4("0.0.0.0", 7777));
        std.debug.print("open to LAN on port 7777\n", .{});
    }
    var x: f32 = 0;
    var z: f32 = 0;
    var input: Input = .{ .dx = 0, .dz = 0 };

    // the game's client half: the local player
    const client = try Net.Client.connectLoopback(gpa, io, server, .{ .name = "local" }, .{});
    defer client.destroy();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tick: u32 = 0;
    while (tick < ticks) : (tick += 1) {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();

        // server tick: apply inputs, then send the new state
        for (try server.poll(a)) |ev| switch (ev.kind) {
            .join_request => |join| {
                std.debug.print("server: {s} joined\n", .{join.name});
                server.accept(ev.client);
            },
            .message => |msg| input = msg.input,
            .disconnected => |reason| {
                std.debug.print("server: {f} left ({t})\n", .{ ev.client, reason.kind });
            },
        };
        x += @as(f32, @floatFromInt(input.dx)) * speed * tick_ms / 1000;
        z += @as(f32, @floatFromInt(input.dz)) * speed * tick_ms / 1000;
        try server.broadcast(.{ .position = .{ .tick = tick, .x = x, .z = z } });

        // client tick: show what the server says, send what the player pressed
        for (try client.poll(a)) |ev| switch (ev) {
            .connected => |id| std.debug.print("client: playing as {f}\n", .{id}),
            .message => |msg| if (msg.position.tick % 10 == 0) {
                std.debug.print("client: tick {d} at ({d:.1}, {d:.1})\n", .{
                    msg.position.tick,
                    msg.position.x,
                    msg.position.z,
                });
            },
            .disconnected => |reason| return std.debug.print("client: disconnected: {t}\n", .{reason.kind}),
        };
        if (client.state == .connected) {
            // walk east, then north
            const walk: Input = if (tick < ticks / 2) .{ .dx = 1, .dz = 0 } else .{ .dx = 0, .dz = 1 };
            try client.send(.{ .input = walk });
        }
        try io.sleep(.fromMilliseconds(tick_ms), .awake);
    }
    std.debug.print("done\n", .{});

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
