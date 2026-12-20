//! Servers and clients talking to each other, over loopback and TCP.

const std = @import("std");
const cs = @import("client_server");
const testing = std.testing;
const Io = std.Io;

const Join = struct { name: []const u8 };

const ClientMsg = union(enum) {
    say: []const u8,
    move: struct { x: f32, y: f32, z: f32 },
};

const ServerMsg = union(enum) {
    said: struct { who: []const u8, text: []const u8 },
    welcome: u32,
};

const Net = cs.Protocol(.{
    .id = "TEST".*,
    .version = 3,
    .Join = Join,
    .ClientMsg = ClientMsg,
    .ServerMsg = ServerMsg,
});

/// Another build of the game, one version behind.
const OldNet = cs.Protocol(.{
    .id = "TEST".*,
    .version = 2,
    .Join = Join,
    .ClientMsg = ClientMsg,
    .ServerMsg = ServerMsg,
});

const fast: cs.Config = .{
    .keepalive_ms = 20,
    .timeout_ms = 2000,
    .close_timeout_ms = 500,
};

/// Polls a server and its clients like a game's tick would, keeping what they saw.
const Harness = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    server: *Net.Server,
    server_events: std.ArrayList(Net.Server.Event) = .empty,
    /// accept every join, or turn them away with this
    reject_with: ?[]const u8 = null,

    fn init(config: cs.Config) !Harness {
        return .{
            .gpa = testing.allocator,
            .io = testing.io,
            .arena = .init(testing.allocator),
            .server = try Net.Server.create(testing.allocator, testing.io, config),
        };
    }

    fn deinit(self: *Harness) void {
        self.server.destroy();
        self.arena.deinit();
    }

    /// One tick of the server and the clients; their events stay in the arena.
    fn tick(self: *Harness, clients: []const *Client) !void {
        const a = self.arena.allocator();
        for (try self.server.poll(a)) |ev| {
            try self.server_events.append(a, ev);
            switch (ev.kind) {
                .join_request => if (self.reject_with) |why| {
                    self.server.reject(ev.client, why);
                } else {
                    self.server.accept(ev.client);
                },
                else => {},
            }
        }
        for (clients) |c| for (try c.net.poll(a)) |ev| try c.events.append(a, ev);
        try self.io.sleep(.fromMilliseconds(1), .awake);
    }

    /// Ticks until `done` says so, or fails after a few seconds.
    fn until(
        self: *Harness,
        clients: []const *Client,
        ctx: anytype,
        comptime done: fn (@TypeOf(ctx)) bool,
    ) !void {
        const start = Io.Timestamp.now(self.io, .awake);
        while (!done(ctx)) {
            try self.tick(clients);
            const waited = start.durationTo(Io.Timestamp.now(self.io, .awake));
            if (waited.toMilliseconds() > 5000) return error.TimedOut;
        }
    }

    fn serverSaw(self: *const Harness, comptime tag: ServerEventTag) usize {
        var n: usize = 0;
        for (self.server_events.items) |ev| n += @intFromBool(ev.kind == tag);
        return n;
    }
};

const ServerEventTag = std.meta.Tag(@FieldType(Net.Server.Event, "kind"));

const Client = struct {
    net: *Net.Client,
    events: std.ArrayList(Net.Client.Event) = .empty,

    fn connected(self: *const Client) bool {
        for (self.events.items) |ev| if (ev == .connected) return true;
        return false;
    }

    fn disconnectReason(self: *const Client) ?cs.DisconnectReason {
        for (self.events.items) |ev| if (ev == .disconnected) return ev.disconnected;
        return null;
    }

    fn messages(self: *const Client) usize {
        var n: usize = 0;
        for (self.events.items) |ev| n += @intFromBool(ev == .message);
        return n;
    }
};

fn allConnected(clients: []const *Client) bool {
    for (clients) |c| if (!c.connected()) return false;
    return true;
}

fn allDisconnected(clients: []const *Client) bool {
    for (clients) |c| if (c.disconnectReason() == null) return false;
    return true;
}

fn loopbackClient(h: *Harness, name: []const u8) !Client {
    return .{ .net = try Net.Client.connectLoopback(h.gpa, h.io, h.server, .{ .name = name }, fast) };
}

test "join, talk both ways and leave, over loopback" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    var steve = try loopbackClient(&h, "steve");
    defer steve.net.destroy();
    const clients: []const *Client = &.{&steve};

    try h.until(clients, clients, allConnected);
    try testing.expectEqual(1, h.serverSaw(.join_request));
    const join = h.server_events.items[0];
    try testing.expectEqualStrings("steve", join.kind.join_request.name);
    try testing.expect(steve.net.id.?.eql(join.client));
    try testing.expect(h.server.isJoined(join.client));

    try steve.net.send(.{ .say = "hello" });
    try steve.net.send(.{ .move = .{ .x = 1, .y = 2, .z = 3 } });
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.message) == 2;
        }
    }.f);
    const said = h.server_events.items[1].kind.message;
    try testing.expectEqualStrings("hello", said.say);
    try testing.expectEqual(3, h.server_events.items[2].kind.message.move.z);

    try h.server.send(join.client, .{ .said = .{ .who = "server", .text = "hi steve" } });
    try h.until(clients, &steve, struct {
        fn f(c: *Client) bool {
            return c.messages() == 1;
        }
    }.f);
    const reply = steve.events.items[1].message.said;
    try testing.expectEqualStrings("hi steve", reply.text);

    steve.net.disconnect();
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.disconnected) == 1;
        }
    }.f);
    const gone = h.server_events.items[h.server_events.items.len - 1];
    try testing.expectEqual(.left, gone.kind.disconnected.kind);
    try testing.expect(gone.client.eql(join.client));
    try testing.expect(!h.server.isJoined(join.client));
    try h.until(clients, clients, allDisconnected);
}

test "broadcast reaches every client, and one leaving doesn't stop the others" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    var a = try loopbackClient(&h, "a");
    defer a.net.destroy();
    var b = try loopbackClient(&h, "b");
    defer b.net.destroy();
    var c = try loopbackClient(&h, "c");
    defer c.net.destroy();
    const clients: []const *Client = &.{ &a, &b, &c };
    try h.until(clients, clients, allConnected);

    try h.server.broadcast(.{ .welcome = 1 });
    try h.until(clients, clients, struct {
        fn f(cs_: []const *Client) bool {
            for (cs_) |cl| if (cl.messages() != 1) return false;
            return true;
        }
    }.f);

    b.net.disconnect();
    try h.until(clients, &b, struct {
        fn f(cl: *Client) bool {
            return cl.disconnectReason() != null;
        }
    }.f);

    try h.server.broadcast(.{ .welcome = 2 });
    const left: []const *Client = &.{ &a, &c };
    try h.until(clients, left, struct {
        fn f(cs_: []const *Client) bool {
            for (cs_) |cl| if (cl.messages() != 2) return false;
            return true;
        }
    }.f);
    try testing.expectEqual(1, b.messages());
    try testing.expectEqual(2, h.server.playerCount());
}

test "a kicked client hears why" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    var a = try loopbackClient(&h, "griefer");
    defer a.net.destroy();
    const clients: []const *Client = &.{&a};
    try h.until(clients, clients, allConnected);

    h.server.kick(a.net.id.?, "no griefing");
    try h.until(clients, clients, allDisconnected);
    const reason = a.disconnectReason().?;
    try testing.expectEqual(.kicked, reason.kind);
    try testing.expectEqualStrings("no griefing", reason.message);
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.disconnected) == 1;
        }
    }.f);
    try testing.expectError(error.NotConnected, a.net.send(.{ .say = "hello?" }));
}

test "the game can turn a join down" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    h.reject_with = "banned";
    var a = try loopbackClient(&h, "x");
    defer a.net.destroy();
    const clients: []const *Client = &.{&a};
    try h.until(clients, clients, allDisconnected);
    try testing.expect(!a.connected());
    try testing.expectEqual(.rejected, a.disconnectReason().?.kind);
    try testing.expectEqualStrings("banned", a.disconnectReason().?.message);
}

test "a full server turns clients away" {
    var config = fast;
    config.max_clients = 1;
    var h: Harness = try .init(config);
    defer h.deinit();
    var a = try loopbackClient(&h, "a");
    defer a.net.destroy();
    var b = try loopbackClient(&h, "b");
    defer b.net.destroy();
    const clients: []const *Client = &.{ &a, &b };
    // both hellos may come in the same tick, in either order: one gets in
    try h.until(clients, clients, struct {
        fn f(cs_: []const *Client) bool {
            const a_in = cs_[0].connected();
            const b_in = cs_[1].connected();
            const a_out = cs_[0].disconnectReason() != null;
            const b_out = cs_[1].disconnectReason() != null;
            return (a_in and b_out) or (b_in and a_out);
        }
    }.f);
    const turned_away = if (a.connected()) b else a;
    try testing.expectEqual(.server_full, turned_away.disconnectReason().?.kind);
    // the server's game never heard of it
    try testing.expectEqual(1, h.serverSaw(.join_request));
}

test "another version is turned away" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    const old = try OldNet.Client.connect(h.gpa, h.io, try h.server.loopback(), .{ .name = "old" }, fast);
    defer old.destroy();
    const start = Io.Timestamp.now(h.io, .awake);
    var reason: ?cs.DisconnectReason = null;
    while (reason == null) {
        try h.tick(&.{});
        for (try old.poll(h.arena.allocator())) |ev| {
            try testing.expect(ev != .connected);
            if (ev == .disconnected) reason = ev.disconnected;
        }
        if (start.durationTo(Io.Timestamp.now(h.io, .awake)).toMilliseconds() > 5000) return error.TimedOut;
    }
    try testing.expectEqual(.version_mismatch, reason.?.kind);
    try testing.expectEqualStrings("server is version 3, client is version 2", reason.?.message);
    try testing.expectEqual(0, h.serverSaw(.join_request));
}

test "keepalive measures the round trip, and a silent peer times out" {
    var config = fast;
    config.timeout_ms = 200;
    var h: Harness = try .init(config);
    defer h.deinit();
    var a = try loopbackClient(&h, "a");
    defer a.net.destroy();
    const clients: []const *Client = &.{&a};
    try h.until(clients, clients, allConnected);
    const id = a.net.id.?;
    try h.until(clients, h.server, struct {
        fn f(s: *Net.Server) bool {
            for (0..s.slots.len) |i| {
                const slot = s.slots[i];
                if (slot.conn) |conn| if (conn.rtt_ns != null) return true;
            }
            return false;
        }
    }.f);
    try testing.expect(h.server.roundTrip(id) != null);

    // the client stops polling, so it stops answering pings
    try h.until(&.{}, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.disconnected) == 1;
        }
    }.f);
    const gone = h.server_events.items[h.server_events.items.len - 1].kind.disconnected;
    try testing.expectEqual(.timed_out, gone.kind);
}

test "garbage from a peer is a protocol error, not a crash" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    const conn = try h.server.loopback();
    defer conn.destroy();
    try conn.send(&.{try h.gpa.dupe(u8, "definitely not a hello")});
    // the server answers with a disconnect, waits for this end to close, and gives up
    // after `close_timeout_ms`
    try h.tick(&.{});
    try h.until(&.{}, h.server, struct {
        fn f(s: *Net.Server) bool {
            return s.connectionCount() == 0;
        }
    }.f);
    const f = (try conn.receive()).?;
    defer h.gpa.free(f);
    const msg = try cs.codec.decodeBytes(Net.ToClient, f, h.arena.allocator());
    try testing.expectEqual(.protocol_error, msg.control.disconnect.kind);
    try testing.expectEqual(null, try conn.receive());
}

test "many clients over TCP at once" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    try h.server.listenTcp(try .parseIp4("127.0.0.1", 0));
    const address = h.server.tcpAddress().?;
    try testing.expect(address.getPort() != 0);

    var a: Client = .{ .net = try Net.Client.connectTcp(h.gpa, h.io, address, .{ .name = "a" }, fast) };
    defer a.net.destroy();
    var b: Client = .{ .net = try Net.Client.connectTcp(h.gpa, h.io, address, .{ .name = "b" }, fast) };
    defer b.net.destroy();
    // and one in the same process, like a player hosting the game
    var host = try loopbackClient(&h, "host");
    defer host.net.destroy();
    const clients: []const *Client = &.{ &a, &b, &host };
    try h.until(clients, clients, allConnected);

    // a big message, many frames' worth of TCP segments
    const big = try h.gpa.alloc(u8, 1 << 20);
    defer h.gpa.free(big);
    for (big, 0..) |*byte, i| byte.* = @truncate(i *% 31);
    try a.net.send(.{ .say = big });
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.message) == 1;
        }
    }.f);
    for (h.server_events.items) |ev| if (ev.kind == .message) {
        try testing.expectEqualSlices(u8, big, ev.kind.message.say);
    };

    try h.server.broadcastExcept(a.net.id.?, .{ .said = .{ .who = "a", .text = "big" } });
    try h.until(clients, clients[1..], struct {
        fn f(cs_: []const *Client) bool {
            for (cs_) |cl| if (cl.messages() != 1) return false;
            return true;
        }
    }.f);
    try testing.expectEqual(0, a.messages());

    // a dropping off TCP leaves b and the host connected
    a.net.disconnect();
    try h.until(clients, &a, struct {
        fn f(cl: *Client) bool {
            return cl.disconnectReason() != null;
        }
    }.f);
    try h.server.broadcast(.{ .welcome = 9 });
    try h.until(clients, clients[1..], struct {
        fn f(cs_: []const *Client) bool {
            for (cs_) |cl| if (cl.messages() != 2) return false;
            return true;
        }
    }.f);
    try testing.expectEqual(.left, a.disconnectReason().?.kind);
}

test "stopping the server tells the clients" {
    var h: Harness = try .init(fast);
    try h.server.listenTcp(try .parseIp4("127.0.0.1", 0));
    var a: Client = .{ .net = try Net.Client.connectTcp(
        h.gpa,
        h.io,
        h.server.tcpAddress().?,
        .{ .name = "a" },
        fast,
    ) };
    defer a.net.destroy();
    const clients: []const *Client = &.{&a};
    try h.until(clients, clients, allConnected);

    // the client keeps polling on its own while the server shuts down
    const poller = try h.io.concurrent(struct {
        fn run(c: *Client, io: Io) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            while (c.disconnectReason() == null) {
                for (try c.net.poll(arena.allocator())) |ev| if (ev == .disconnected) {
                    try testing.expectEqual(.server_shutdown, ev.disconnected.kind);
                    return;
                };
                try io.sleep(.fromMilliseconds(1), .awake);
            }
        }
    }.run, .{ &a, h.io });
    var p = poller;
    h.deinit();
    try p.await(h.io);
}
