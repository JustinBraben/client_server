//! Servers and clients talking to each other, over loopback and UDP.

const std = @import("std");
const cs = @import("client_server");
const testing = std.testing;
const Io = std.Io;
const net = std.Io.net;

const Join = struct { name: []const u8 };

const ClientMsg = union(enum) {
    say: []const u8,
    move: struct { x: f32, y: f32, z: f32 },
    count: u32,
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
    .retry_ms = 50,
    .linger_ms = 500,
};

const localhost: net.IpAddress = .{ .ip4 = .loopback(0) };

/// Polls and flushes a server and its clients like a game's tick would, keeping
/// what they saw.
const Harness = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    server: *Net.Server,
    server_events: std.ArrayList(Net.Server.Event) = .empty,
    /// accept every join, or turn them away with this
    reject_with: ?[]const u8 = null,
    destroyed: bool = false,

    fn init(config: cs.Config) !Harness {
        return .{
            .gpa = testing.allocator,
            .io = testing.io,
            .arena = .init(testing.allocator),
            .server = try Net.Server.create(testing.allocator, testing.io, config),
        };
    }

    fn deinit(self: *Harness) void {
        if (!self.destroyed) self.server.destroy();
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
        self.server.flush();
        for (clients) |c| c.net.flush();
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
            if (waited.toMilliseconds() > 8000) return error.TimedOut;
        }
    }

    /// Ticks for a while.
    fn ticks(self: *Harness, clients: []const *Client, ms: i64) !void {
        const start = Io.Timestamp.now(self.io, .awake);
        while (start.durationTo(Io.Timestamp.now(self.io, .awake)).toMilliseconds() < ms) {
            try self.tick(clients);
        }
    }

    fn serverSaw(self: *const Harness, comptime tag: ServerEventTag) usize {
        var n: usize = 0;
        for (self.server_events.items) |ev| n += @intFromBool(ev.kind == tag);
        return n;
    }

    fn lastServerEvent(self: *const Harness, comptime tag: ServerEventTag) ?Net.Server.Event {
        var i = self.server_events.items.len;
        while (i > 0) {
            i -= 1;
            if (self.server_events.items[i].kind == tag) return self.server_events.items[i];
        }
        return null;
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

fn udpClient(h: *Harness, name: []const u8, config: cs.Config) !Client {
    return .{ .net = try Net.Client.connectUdp(
        h.gpa,
        h.io,
        h.server.udpAddress().?,
        .{ .name = name },
        config,
    ) };
}

test "join, talk both ways and leave, over loopback" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    var steve = try loopbackClient(&h, "steve");
    defer steve.net.destroy();
    const clients: []const *Client = &.{&steve};
    try testing.expectEqual(.joining, steve.net.state());

    try h.until(clients, clients, allConnected);
    try testing.expectEqual(.connected, steve.net.state());
    try testing.expectEqual(1, h.serverSaw(.join_request));
    const join = h.server_events.items[0];
    try testing.expectEqualStrings("steve", join.kind.join_request.name);
    try testing.expect(steve.net.id.?.eql(join.client));
    try testing.expect(h.server.isJoined(join.client));

    try steve.net.send(.reliable, .{ .say = "hello" });
    try steve.net.send(.sequenced, .{ .move = .{ .x = 1, .y = 2, .z = 3 } });
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.message) == 2;
        }
    }.f);
    var saw_hello = false;
    var saw_move = false;
    for (h.server_events.items) |ev| if (ev.kind == .message) switch (ev.kind.message) {
        .say => |s| saw_hello = std.mem.eql(u8, s, "hello"),
        .move => |m| saw_move = m.z == 3,
        .count => {},
    };
    try testing.expect(saw_hello and saw_move);

    try h.server.send(join.client, .reliable, .{ .said = .{ .who = "server", .text = "hi steve" } });
    try h.until(clients, &steve, struct {
        fn f(c: *Client) bool {
            return c.messages() == 1;
        }
    }.f);
    for (steve.events.items) |ev| if (ev == .message) {
        try testing.expectEqualStrings("hi steve", ev.message.said.text);
    };

    // pings have run by now: both ends know the round trip, the client the clock
    try h.ticks(clients, 50);
    try testing.expect(h.server.roundTrip(join.client) != null);
    try testing.expect(steve.net.roundTrip() != null);
    const server_time = steve.net.serverTime().?;
    try testing.expect(@abs(server_time - h.server.time()) < 20 * std.time.ns_per_ms);

    steve.net.disconnect();
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.disconnected) == 1;
        }
    }.f);
    const gone = h.lastServerEvent(.disconnected).?;
    try testing.expectEqual(.left, gone.kind.disconnected.kind);
    try testing.expect(gone.client.eql(join.client));
    try testing.expect(!h.server.isJoined(join.client));
    try h.until(clients, clients, allDisconnected);
    try testing.expectEqual(.closed, steve.net.state());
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

    try h.server.broadcast(.reliable, .{ .welcome = 1 });
    try h.until(clients, clients, struct {
        fn f(cs_: []const *Client) bool {
            for (cs_) |cl| if (cl.messages() != 1) return false;
            return true;
        }
    }.f);

    b.net.disconnect();
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.disconnected) == 1;
        }
    }.f);

    try h.server.broadcast(.reliable, .{ .welcome = 2 });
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
    const id = a.net.id.?;

    h.server.kick(id, "no griefing");
    try h.until(clients, clients, allDisconnected);
    const reason = a.disconnectReason().?;
    try testing.expectEqual(.kicked, reason.kind);
    try testing.expectEqualStrings("no griefing", reason.message);
    try testing.expectEqual(1, h.serverSaw(.disconnected));
    try testing.expectError(error.NotConnected, a.net.send(.reliable, .{ .say = "hello?" }));
    try testing.expectError(error.NotConnected, h.server.send(id, .reliable, .{ .welcome = 0 }));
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
    // it stays turned down: no second join request from its retries
    try h.ticks(clients, 100);
    try testing.expectEqual(1, h.serverSaw(.join_request));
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
    // both ask in the same tick, in either order: one gets in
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
    try h.server.listenUdp(localhost);
    const old = try OldNet.Client.connectUdp(
        h.gpa,
        h.io,
        h.server.udpAddress().?,
        .{ .name = "old" },
        fast,
    );
    defer old.destroy();
    const start = Io.Timestamp.now(h.io, .awake);
    var reason: ?cs.DisconnectReason = null;
    while (reason == null) {
        try h.tick(&.{});
        for (try old.poll(h.arena.allocator())) |ev| {
            try testing.expect(ev != .connected);
            if (ev == .disconnected) reason = ev.disconnected;
        }
        old.flush();
        if (start.durationTo(Io.Timestamp.now(h.io, .awake)).toMilliseconds() > 5000) return error.TimedOut;
    }
    try testing.expectEqual(.version_mismatch, reason.?.kind);
    try testing.expectEqualStrings("server is version 3, client is version 2", reason.?.message);
    try testing.expectEqual(0, h.serverSaw(.join_request));
}

test "a silent client times out, and so does a server that never answers" {
    var config = fast;
    config.timeout_ms = 200;
    var h: Harness = try .init(config);
    defer h.deinit();
    var a = try loopbackClient(&h, "a");
    defer a.net.destroy();
    const clients: []const *Client = &.{&a};
    try h.until(clients, clients, allConnected);

    // the client stops polling, so it stops pinging
    try h.until(&.{}, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.disconnected) == 1;
        }
    }.f);
    try testing.expectEqual(.timed_out, h.lastServerEvent(.disconnected).?.kind.disconnected.kind);

    // nobody listens on this port
    const nobody = try localhost.bind(h.io, .{ .mode = .dgram, .protocol = .udp });
    const address = nobody.address;
    nobody.close(h.io);
    var lost: Client = .{ .net = try Net.Client.connectUdp(
        h.gpa,
        h.io,
        address,
        .{ .name = "lost" },
        config,
    ) };
    defer lost.net.destroy();
    const alone: []const *Client = &.{&lost};
    try h.until(alone, alone, allDisconnected);
    try testing.expectEqual(.timed_out, lost.disconnectReason().?.kind);
    try testing.expectEqualStrings("the server didn't answer", lost.disconnectReason().?.message);
}

test "garbage datagrams are ignored" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    try h.server.listenUdp(localhost);
    var a = try udpClient(&h, "a", fast);
    defer a.net.destroy();
    const clients: []const *Client = &.{&a};
    try h.until(clients, clients, allConnected);

    const rogue = try localhost.bind(h.io, .{ .mode = .dgram, .protocol = .udp });
    defer rogue.close(h.io);
    const to = h.server.udpAddress().?;
    var buf: [cs.packet.max_packet]u8 = undefined;
    // not ours; ours but cut short; a payload with a made-up session; a response
    // with a made-up token
    try rogue.send(h.io, &to, "definitely not a packet");
    try rogue.send(h.io, &to, "TEST\x06\x01\x02");
    var payload: cs.packet.Builder = .{};
    payload.add(.{ .delivery = .reliable, .id = 0, .data = "\x01\x02" });
    try rogue.send(h.io, &to, payload.finish("TEST".*, 1234, 0, 0, 0));
    try rogue.send(h.io, &to, cs.packet.write(&buf, "TEST".*, .{ .response = .{
        .nonce = 1,
        .token = 2,
        .join = "\x01\x00\x00\x00x",
    } }));
    try h.ticks(clients, 50);

    try testing.expectEqual(1, h.server.connectionCount());
    try testing.expectEqual(1, h.serverSaw(.join_request));
    try a.net.send(.reliable, .{ .say = "still here" });
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.message) == 1;
        }
    }.f);
}

test "many clients over UDP, and a big message through 10% loss" {
    var config = fast;
    config.simulate = .{
        .loss = 0.1,
        .latency_ms = 5,
        .jitter_ms = 5,
        .duplicate = 0.02,
        .seed = 42,
    };
    config.send_rate = 4 * 1024 * 1024;
    // a whole MiB of text, plus the message's own few bytes
    config.max_message_len = 2 * 1024 * 1024;
    var h: Harness = try .init(config);
    defer h.deinit();
    try h.server.listenUdp(localhost);
    try testing.expect(h.server.udpAddress().?.getPort() != 0);

    var a = try udpClient(&h, "a", config);
    defer a.net.destroy();
    var b = try udpClient(&h, "b", config);
    defer b.net.destroy();
    // and one in the same process, like a player hosting the game
    var host = try loopbackClient(&h, "host");
    defer host.net.destroy();
    const clients: []const *Client = &.{ &a, &b, &host };
    try h.until(clients, clients, allConnected);

    const big = try h.gpa.alloc(u8, 1 << 20);
    defer h.gpa.free(big);
    for (big, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% (i >> 9));
    try a.net.send(.reliable, .{ .say = big });
    try a.net.send(.reliable, .{ .say = "after" });
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.message) == 2;
        }
    }.f);
    var said: [2][]const u8 = undefined;
    var n: usize = 0;
    for (h.server_events.items) |ev| if (ev.kind == .message) {
        said[n] = ev.kind.message.say;
        n += 1;
    };
    try testing.expectEqualSlices(u8, big, said[0]);
    try testing.expectEqualStrings("after", said[1]);

    try h.server.broadcastExcept(a.net.id.?, .reliable, .{ .said = .{ .who = "a", .text = "big" } });
    try h.until(clients, clients[1..], struct {
        fn f(cs_: []const *Client) bool {
            for (cs_) |cl| if (cl.messages() != 1) return false;
            return true;
        }
    }.f);
    try testing.expectEqual(0, a.messages());

    a.net.disconnect();
    try h.until(clients, &h, struct {
        fn f(hh: *Harness) bool {
            return hh.serverSaw(.disconnected) == 1;
        }
    }.f);
    try h.server.broadcast(.reliable, .{ .welcome = 9 });
    try h.until(clients, clients[1..], struct {
        fn f(cs_: []const *Client) bool {
            for (cs_) |cl| if (cl.messages() != 2) return false;
            return true;
        }
    }.f);
    try testing.expectEqual(.left, h.lastServerEvent(.disconnected).?.kind.disconnected.kind);
    try testing.expect(h.server.stats(b.net.id.?).?.rtt_ms > 0);
}

test "suspending for a hot reload loses and repeats nothing" {
    var config = fast;
    config.simulate = .{
        .loss = 0.1,
        .latency_ms = 3,
        .jitter_ms = 3,
        .duplicate = 0.05,
        .seed = 9,
    };
    var h: Harness = try .init(config);
    defer h.deinit();
    try h.server.listenUdp(localhost);
    var a = try udpClient(&h, "a", config);
    defer a.net.destroy();
    const clients: []const *Client = &.{&a};
    try h.until(clients, clients, allConnected);

    var next: u32 = 0;
    var welcomes: u32 = 0;
    for (0..4) |round| {
        // traffic in flight both ways
        for (0..40) |_| {
            try a.net.send(.reliable, .{ .count = next });
            next += 1;
            welcomes += 1;
            try h.server.broadcast(.reliable, .{ .welcome = welcomes });
            try h.tick(clients);
        }
        // the server reloads, then the client does
        if (round % 2 == 0) h.server.suspendTasks() else a.net.suspendTasks();
        for (0..20) |_| {
            try a.net.send(.reliable, .{ .count = next });
            next += 1;
            try h.tick(clients);
        }
        if (round % 2 == 0) try h.server.resumeTasks() else try a.net.resumeTasks();
    }
    const Ctx = struct { h: *Harness, a: *Client, sent: u32, welcomes: u32 };
    try h.until(clients, Ctx{ .h = &h, .a = &a, .sent = next, .welcomes = welcomes }, struct {
        fn f(ctx: Ctx) bool {
            return ctx.h.serverSaw(.message) == ctx.sent and ctx.a.messages() == ctx.welcomes;
        }
    }.f);
    // a little longer, to catch anything repeated
    try h.ticks(clients, 100);
    var expected: u32 = 0;
    for (h.server_events.items) |ev| if (ev.kind == .message) {
        try testing.expectEqual(expected, ev.kind.message.count);
        expected += 1;
    };
    try testing.expectEqual(next, expected);
    expected = 1;
    for (a.events.items) |ev| if (ev == .message) {
        try testing.expectEqual(expected, ev.message.welcome);
        expected += 1;
    };
    try testing.expectEqual(welcomes + 1, expected);
    try testing.expect(a.disconnectReason() == null);
}

test "stopping the server tells the clients" {
    var h: Harness = try .init(fast);
    defer h.deinit();
    try h.server.listenUdp(localhost);
    var a = try udpClient(&h, "a", fast);
    defer a.net.destroy();
    var b = try loopbackClient(&h, "b");
    defer b.net.destroy();
    const clients: []const *Client = &.{ &a, &b };
    try h.until(clients, clients, allConnected);

    h.server.destroy();
    h.destroyed = true;
    const start = Io.Timestamp.now(h.io, .awake);
    while (!allDisconnected(clients)) {
        const arena = h.arena.allocator();
        for (clients) |c| for (try c.net.poll(arena)) |ev| try c.events.append(arena, ev);
        try h.io.sleep(.fromMilliseconds(1), .awake);
        if (start.durationTo(Io.Timestamp.now(h.io, .awake)).toMilliseconds() > 5000) return error.TimedOut;
    }
    for (clients) |c| try testing.expectEqual(.server_shutdown, c.disconnectReason().?.kind);
}
