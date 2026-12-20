//! Simulated network conditions: loss, latency, jitter, duplication and reordering,
//! applied to datagrams as they are sent. Seeded, so a run can be repeated.
//!
//! `Config.simulate` turns it on for a server or client; the tests use it to check
//! that nothing is lost or repeated, and a game can use it to feel what a bad
//! connection plays like without leaving the desk.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Conditions = struct {
    /// chance that a datagram is dropped, 0 to 1
    loss: f32 = 0,
    /// added one way, to every datagram
    latency_ms: u32 = 0,
    /// up to this much more, at random
    jitter_ms: u32 = 0,
    /// chance that a datagram is sent twice
    duplicate: f32 = 0,
    /// chance that a datagram is held back past the next few
    reorder: f32 = 0,
    seed: u64 = 0,

    pub const none: Conditions = .{};

    pub fn active(c: Conditions) bool {
        return c.loss > 0 or c.latency_ms > 0 or c.jitter_ms > 0 or c.duplicate > 0 or c.reorder > 0;
    }
};

pub fn Sim(comptime Dest: type) type {
    return struct {
        const Self = @This();

        pub const Held = struct {
            due: i64,
            dest: Dest,
            /// owned, freed by whoever takes it
            data: []u8,
        };

        gpa: Allocator,
        conditions: Conditions,
        prng: std.Random.DefaultPrng,
        held: std.ArrayList(Held) = .empty,

        pub fn init(gpa: Allocator, conditions: Conditions) Self {
            return .{
                .gpa = gpa,
                .conditions = conditions,
                .prng = .init(conditions.seed),
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.held.items) |h| self.gpa.free(h.data);
            self.held.deinit(self.gpa);
        }

        /// Takes a datagram to deliver later (or never). `now` is in nanoseconds.
        pub fn push(self: *Self, now: i64, dest: Dest, data: []const u8) Allocator.Error!void {
            const r = self.prng.random();
            const c = self.conditions;
            if (c.loss > 0 and r.float(f32) < c.loss) return;
            const copies: usize = if (c.duplicate > 0 and r.float(f32) < c.duplicate) 2 else 1;
            for (0..copies) |_| {
                var delay_ms: u64 = c.latency_ms;
                if (c.jitter_ms > 0) delay_ms += r.uintLessThan(u32, c.jitter_ms + 1);
                if (c.reorder > 0 and r.float(f32) < c.reorder) delay_ms += 5 + c.jitter_ms + c.latency_ms / 2;
                const copy = try self.gpa.dupe(u8, data);
                errdefer self.gpa.free(copy);
                try self.held.append(self.gpa, .{
                    .due = now + @as(i64, @intCast(delay_ms * std.time.ns_per_ms)),
                    .dest = dest,
                    .data = copy,
                });
            }
        }

        /// The next datagram due by `now`, earliest first. The caller owns its data.
        pub fn next(self: *Self, now: i64) ?Held {
            var best: ?usize = null;
            for (self.held.items, 0..) |h, i| {
                if (h.due > now) continue;
                if (best == null or h.due < self.held.items[best.?].due) best = i;
            }
            const i = best orelse return null;
            return self.held.orderedRemove(i);
        }

        /// When the next held datagram is due, if any.
        pub fn nextDue(self: *const Self) ?i64 {
            var due: ?i64 = null;
            for (self.held.items) |h| due = if (due) |d| @min(d, h.due) else h.due;
            return due;
        }
    };
}

test "a clean link delivers everything at once, in order" {
    var sim: Sim(u8) = .init(std.testing.allocator, .none);
    defer sim.deinit();
    for (0..10) |i| try sim.push(0, @intCast(i), "x");
    for (0..10) |i| {
        const h = sim.next(0).?;
        defer std.testing.allocator.free(h.data);
        try std.testing.expectEqual(@as(u8, @intCast(i)), h.dest);
    }
    try std.testing.expectEqual(null, sim.next(0));
}

test "loss, latency and duplication are roughly as asked" {
    var sim: Sim(void) = .init(std.testing.allocator, .{
        .loss = 0.25,
        .latency_ms = 50,
        .duplicate = 0.1,
        .seed = 1,
    });
    defer sim.deinit();
    for (0..4000) |_| try sim.push(0, {}, "x");
    try std.testing.expectEqual(null, sim.next(49 * std.time.ns_per_ms));
    var count: usize = 0;
    while (sim.next(50 * std.time.ns_per_ms)) |h| {
        std.testing.allocator.free(h.data);
        count += 1;
    }
    // 4000 * 0.75 * 1.1 = 3300
    try std.testing.expect(count > 3100 and count < 3500);
}
