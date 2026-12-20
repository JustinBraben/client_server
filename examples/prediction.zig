//! Client-side prediction with server reconciliation, the way a game hides latency
//! without giving up an authoritative server. `zig build run-prediction`.
//!
//! The server and one client run in this process over loopback, with 80 ms of
//! simulated latency each way, jitter and 5% loss: a round trip of about 160 ms, plus
//! up to a tick each way waiting for the other side's next flush.
//!
//! - The client moves its own player at once from its inputs (prediction), and sends
//!   each input, numbered, to the server. Inputs go `.sequenced`, each message
//!   repeating the last few, so a lost one is covered by the next.
//! - The server applies inputs in order: it is the authority. Its snapshots, also
//!   `.sequenced`, say where the player is and the last input that got it there.
//! - On each snapshot the client goes back to the server's position and replays the
//!   inputs the server hasn't seen yet (reconciliation). With the same step function
//!   on both sides that lands where the prediction already was: the correction stays
//!   near zero, unless inputs were lost beyond what the repeats cover.
//! - Another player, moved by the server, is drawn 100 ms behind the newest snapshot
//!   that could have arrived (the server's clock, `Client.serverTime`, less half the
//!   round trip), interpolated between the two snapshots around that moment.

const std = @import("std");
const cs = @import("client_server");

const Move = struct {
    /// -1, 0 or 1 on each axis
    dx: i8 = 0,
    dz: i8 = 0,
};

/// How many recent inputs each input message repeats.
const redundancy = 8;

const Pos = struct {
    x: f32 = 0,
    z: f32 = 0,

    fn dist(a: Pos, b: Pos) f32 {
        return std.math.hypot(a.x - b.x, a.z - b.z);
    }
};

const Net = cs.Protocol(.{
    .id = "PRED".*,
    .version = 1,
    .ClientMsg = union(enum) {
        /// `moves[i]` is input number `newest - i`
        inputs: struct { newest: u32, moves: [redundancy]Move },
    },
    .ServerMsg = union(enum) {
        snapshot: struct {
            /// on the server's clock, in nanoseconds
            time: i64,
            you: Pos,
            /// the newest of our inputs that `you` includes
            last_input: u32,
            other: Pos,
        },
    },
});

const tick_ms = 33;
const dt: f32 = @as(f32, tick_ms) / 1000;
const speed = 4.0; // blocks per second
const interpolation_delay_ns = 100 * std.time.ns_per_ms;

/// The movement rule, the same on both sides: what makes prediction work.
fn step(p: Pos, m: Move) Pos {
    return .{
        .x = p.x + @as(f32, @floatFromInt(m.dx)) * speed * dt,
        .z = p.z + @as(f32, @floatFromInt(m.dz)) * speed * dt,
    };
}

/// Where the server's other player is at a moment on its clock: it walks a circle.
fn otherTruth(time_ns: i64) Pos {
    const t = @as(f32, @floatFromInt(time_ns)) / std.time.ns_per_s;
    return .{ .x = 10 + 3 * @cos(t), .z = 3 * @sin(t) };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const config: cs.Config = .{
        .simulate = .{
            .latency_ms = 80,
            .jitter_ms = 10,
            .loss = 0.05,
            .seed = 1,
        },
    };

    const server = try Net.Server.create(gpa, io, config);
    defer server.destroy();
    var server_side: ServerSide = .{};

    const client = try Net.Client.connectLoopback(gpa, io, server, {}, config);
    defer client.destroy();
    var client_side: ClientSide = .{};

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tick: u32 = 0;
    while (tick < 240) : (tick += 1) {
        _ = arena.reset(.retain_capacity);
        try server_side.tick(server, arena.allocator());
        try client_side.tick(client, arena.allocator(), tick);
        server.flush();
        client.flush();
        try io.sleep(.fromMilliseconds(tick_ms), .awake);
    }

    std.debug.print(
        "\n{d} snapshots; largest correction {d:.3} blocks; other player off by {d:.3} at most\n",
        .{ client_side.snapshots, client_side.worst_correction, client_side.worst_other_error },
    );
}

const ServerSide = struct {
    player: ?cs.ClientId = null,
    pos: Pos = .{},
    /// inputs applied so far: number `applied` is the next one due
    applied: u32 = 0,

    fn tick(self: *ServerSide, server: *Net.Server, arena: std.mem.Allocator) !void {
        for (try server.poll(arena)) |ev| switch (ev.kind) {
            .join_request => {
                server.accept(ev.client);
                self.player = ev.client;
            },
            .message => |msg| {
                // apply every input not applied yet, oldest first; any older than
                // the repeats reach are lost for good, and skipped
                const in = msg.inputs;
                if (in.newest < self.applied) continue;
                const oldest = in.newest -| (redundancy - 1);
                if (self.applied < oldest) self.applied = oldest;
                while (self.applied <= in.newest) : (self.applied += 1) {
                    self.pos = step(self.pos, in.moves[in.newest - self.applied]);
                }
            },
            .disconnected => self.player = null,
        };
        const player = self.player orelse return;
        if (!server.isJoined(player)) return;
        const now = server.time();
        try server.send(player, .sequenced, .{ .snapshot = .{
            .time = now,
            .you = self.pos,
            .last_input = self.applied -% 1,
            .other = otherTruth(now),
        } });
    }
};

const ClientSide = struct {
    predicted: Pos = .{},
    next_input: u32 = 0,
    /// inputs sent, by number, oldest first, until the server has applied them
    pending: [256]Move = undefined,
    pending_from: u32 = 0,
    /// snapshots of the other player on the server's clock
    other: [32]struct { time: i64, pos: Pos } = undefined,
    other_len: usize = 0,
    snapshots: usize = 0,
    worst_correction: f32 = 0,
    worst_other_error: f32 = 0,
    last_correction: f32 = 0,
    server_pos: Pos = .{},

    fn tick(
        self: *ClientSide,
        client: *Net.Client,
        arena: std.mem.Allocator,
        tick_number: u32,
    ) !void {
        for (try client.poll(arena)) |ev| switch (ev) {
            .connected => std.debug.print("connected\n", .{}),
            .message => |msg| self.reconcile(msg.snapshot),
            .disconnected => |reason| std.debug.print("disconnected: {t}\n", .{reason.kind}),
        };
        if (client.state() != .connected) return;

        // the player's input this tick: east for a while, then north, then stop
        const move: Move = switch (tick_number / 60) {
            0 => .{ .dx = 1 },
            1 => .{ .dz = 1 },
            2 => .{ .dx = -1, .dz = -1 },
            else => .{},
        };
        const number = self.next_input;
        self.next_input += 1;
        self.pending[number % self.pending.len] = move;
        self.predicted = step(self.predicted, move);

        var moves: [redundancy]Move = @splat(.{});
        for (&moves, 0..) |*m, i| {
            if (i > number or number - i < self.pending_from) break;
            m.* = self.pending[(number - i) % self.pending.len];
        }
        try client.send(.sequenced, .{ .inputs = .{ .newest = number, .moves = moves } });

        // draw the other player a little in the past, between two snapshots
        var other: ?Pos = null;
        if (client.serverTime()) |now| if (client.roundTrip()) |rtt| {
            const at = now - @divTrunc(@as(i64, @intCast(rtt.toNanoseconds())), 2) - interpolation_delay_ns;
            other = self.interpolateOther(at);
            if (other) |o| self.worst_other_error = @max(self.worst_other_error, o.dist(otherTruth(at)));
        };

        if (tick_number % 15 == 0) {
            const rtt_ms = if (client.roundTrip()) |r| r.toMilliseconds() else 0;
            std.debug.print(
                "tick {d:>3}  you ({d:>6.2}, {d:>6.2})  server ({d:>6.2}, {d:>6.2})  " ++
                    "ahead {d:>3} inputs  correction {d:.3}  rtt {d} ms  other ({d:.2}, {d:.2})\n",
                .{
                    tick_number,
                    self.predicted.x,
                    self.predicted.z,
                    self.server_pos.x,
                    self.server_pos.z,
                    self.next_input - self.pending_from,
                    self.last_correction,
                    rtt_ms,
                    if (other) |o| o.x else 0,
                    if (other) |o| o.z else 0,
                },
            );
        }
    }

    fn reconcile(self: *ClientSide, snap: anytype) void {
        self.snapshots += 1;
        self.server_pos = snap.you;
        // forget inputs the server has applied, and replay the rest from its position
        if (snap.last_input +% 1 > self.pending_from and snap.last_input < self.next_input) {
            self.pending_from = snap.last_input +% 1;
        }
        var replayed = snap.you;
        var n = self.pending_from;
        while (n < self.next_input) : (n += 1) replayed = step(replayed, self.pending[n % self.pending.len]);
        self.last_correction = replayed.dist(self.predicted);
        self.worst_correction = @max(self.worst_correction, self.last_correction);
        self.predicted = replayed;

        // keep the other player's snapshot for interpolation
        if (self.other_len == self.other.len) {
            std.mem.copyForwards(@TypeOf(self.other[0]), self.other[0 .. self.other.len - 1], self.other[1..]);
            self.other_len -= 1;
        }
        self.other[self.other_len] = .{ .time = snap.time, .pos = snap.other };
        self.other_len += 1;
    }

    fn interpolateOther(self: *const ClientSide, time: i64) ?Pos {
        const shots = self.other[0..self.other_len];
        for (0..shots.len -| 1) |i| {
            const a = shots[i];
            const b = shots[i + 1];
            if (a.time <= time and time <= b.time and b.time > a.time) {
                const t: f32 = @as(f32, @floatFromInt(time - a.time)) / @as(f32, @floatFromInt(b.time - a.time));
                return .{
                    .x = a.pos.x + (b.pos.x - a.pos.x) * t,
                    .z = a.pos.z + (b.pos.z - a.pos.z) * t,
                };
            }
        }
        return null;
    }
};
