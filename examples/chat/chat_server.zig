//! A chat server: `zig build run-server -- [port]`.
//!
//! It shows the shape of a game server's main loop: a fixed tick that polls for
//! events, answers join requests, sends what changed, and flushes it out. The first player to join is
//! the operator and can `/kick` others; everyone can `/list`.

const std = @import("std");
const Io = std.Io;
const cs = @import("client_server");
const chat = @import("protocol.zig");
const Net = chat.Net;

const tick_ms = 50;

const Player = struct {
    id: cs.ClientId,
    name: []u8,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const port = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else chat.default_port;

    const server = try Net.Server.create(gpa, io, .{ .max_clients = 16 });
    defer server.destroy();
    try server.listenUdp(try .parseIp4("0.0.0.0", port));
    std.debug.print("chat server listening on UDP port {d}; Ctrl+C to stop\n", .{port});

    var players: std.ArrayList(Player) = .empty;
    defer {
        for (players.items) |p| gpa.free(p.name);
        players.deinit(gpa);
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.retain_capacity);
        for (try server.poll(arena.allocator())) |ev| switch (ev.kind) {
            .join_request => |join| {
                const name = std.mem.trim(u8, join.name, " ");
                if (name.len == 0 or name.len > 16) {
                    server.reject(ev.client, "names are 1 to 16 characters");
                } else if (find(players.items, name) != null) {
                    server.reject(ev.client, "that name is taken");
                } else {
                    try players.append(gpa, .{ .id = ev.client, .name = try gpa.dupe(u8, name) });
                    server.accept(ev.client);
                    std.debug.print("[+] {s} joined as {f}\n", .{ name, ev.client });
                    try server.broadcast(.reliable, .{ .joined = name });
                }
            },
            .message => |msg| switch (msg) {
                .say => |text| try said(server, players.items, ev.client, text),
            },
            .disconnected => |reason| {
                const i = for (players.items, 0..) |p, i| {
                    if (p.id.eql(ev.client)) break i;
                } else continue;
                const player = players.orderedRemove(i);
                defer gpa.free(player.name);
                std.debug.print("[-] {s} left: {t} {s}\n", .{ player.name, reason.kind, reason.message });
                try server.broadcast(.reliable, .{ .left = .{ .who = player.name, .why = reason.message } });
            },
        };
        // everything sent this tick goes out together
        server.flush();
        try io.sleep(.fromMilliseconds(tick_ms), .awake);
    }
}

fn said(server: *Net.Server, players: []const Player, from: cs.ClientId, text: []const u8) !void {
    const sender = players[findId(players, from) orelse return];
    if (std.mem.eql(u8, text, "/list")) {
        var buffer: [512]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        w.print("{d} online:", .{players.len}) catch {};
        for (players) |p| w.print(" {s}", .{p.name}) catch {};
        try server.send(from, .reliable, .{ .info = w.buffered() });
    } else if (std.mem.startsWith(u8, text, "/kick ")) {
        if (!players[0].id.eql(from)) return server.send(from, .reliable, .{ .info = "only the operator can kick" });
        const target = find(players, std.mem.trim(u8, text["/kick ".len..], " ")) orelse
            return server.send(from, .reliable, .{ .info = "no one by that name" });
        server.kick(players[target].id, "kicked by the operator");
    } else if (std.mem.startsWith(u8, text, "/")) {
        try server.send(from, .reliable, .{ .info = "commands: /list, /kick <name>, /quit" });
    } else {
        std.debug.print("<{s}> {s}\n", .{ sender.name, text });
        try server.broadcast(.reliable, .{ .said = .{ .who = sender.name, .text = text } });
    }
}

fn find(players: []const Player, name: []const u8) ?usize {
    for (players, 0..) |p, i| if (std.ascii.eqlIgnoreCase(p.name, name)) return i;
    return null;
}

fn findId(players: []const Player, id: cs.ClientId) ?usize {
    for (players, 0..) |p, i| if (p.id.eql(id)) return i;
    return null;
}
