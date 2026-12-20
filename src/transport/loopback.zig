//! Two connections joined in memory, for a server and a client in the same process
//! (single-player's integrated server). Frames are passed by pointer: nothing is
//! copied, but they are still encoded, so the game runs the same code as over TCP.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const transport = @import("../transport.zig");
const Connection = transport.Connection;

/// Frames in flight in each direction before `send` waits.
pub const capacity = 1024;

const Pipe = struct {
    queue: Io.Queue([]u8),
    buffer: [capacity][]u8,

    fn init(self: *Pipe) void {
        self.queue = .init(&self.buffer);
    }

    fn freeRest(self: *Pipe, io: Io, gpa: Allocator) void {
        var rest: [64][]u8 = undefined;
        while (true) {
            const n = self.queue.getUncancelable(io, &rest, 0) catch return;
            if (n == 0) return;
            for (rest[0..n]) |f| gpa.free(f);
        }
    }
};

const Pair = struct {
    gpa: Allocator,
    io: Io,
    /// frames from end 0 to end 1, and from end 1 to end 0
    pipes: [2]Pipe,
    ends: [2]End,
    /// ends not yet destroyed
    alive: std.atomic.Value(u8),
};

const End = struct {
    pair: *Pair,
    side: u1,

    fn incoming(self: *End) *Pipe {
        return &self.pair.pipes[1 - @as(usize, self.side)];
    }

    fn outgoing(self: *End) *Pipe {
        return &self.pair.pipes[self.side];
    }
};

/// Two connected ends.
pub fn pair(gpa: Allocator, io: Io) Allocator.Error![2]Connection {
    const p = try gpa.create(Pair);
    p.* = .{
        .gpa = gpa,
        .io = io,
        .pipes = undefined,
        .ends = .{ .{ .pair = p, .side = 0 }, .{ .pair = p, .side = 1 } },
        .alive = .init(2),
    };
    for (&p.pipes) |*pipe| pipe.init();
    return .{
        .{ .ptr = &p.ends[0], .vtable = &vtable },
        .{ .ptr = &p.ends[1], .vtable = &vtable },
    };
}

const vtable: Connection.VTable = .{
    .receive = receive,
    .send = send,
    .finish = finish,
    .shutdown = shutdown,
    .destroy = destroy,
};

fn receive(ptr: *anyopaque) transport.ReceiveError!?[]u8 {
    const end: *End = @ptrCast(@alignCast(ptr));
    return end.incoming().queue.getOne(end.pair.io) catch |err| switch (err) {
        error.Closed => null,
        error.Canceled => error.Canceled,
    };
}

fn send(ptr: *anyopaque, frames: []const []u8) transport.SendError!void {
    const end: *End = @ptrCast(@alignCast(ptr));
    const io = end.pair.io;
    var sent: usize = 0;
    defer for (frames[sent..]) |f| end.pair.gpa.free(f);
    while (sent < frames.len) {
        sent += end.outgoing().queue.put(io, frames[sent..], 1) catch |err| switch (err) {
            error.Closed => return error.ConnectionLost,
            error.Canceled => return error.Canceled,
        };
    }
}

fn finish(ptr: *anyopaque) void {
    const end: *End = @ptrCast(@alignCast(ptr));
    end.outgoing().queue.close(end.pair.io);
}

fn shutdown(ptr: *anyopaque) void {
    const end: *End = @ptrCast(@alignCast(ptr));
    end.outgoing().queue.close(end.pair.io);
    end.incoming().queue.close(end.pair.io);
}

fn destroy(ptr: *anyopaque) void {
    const end: *End = @ptrCast(@alignCast(ptr));
    const p = end.pair;
    // the other end may still be sending or receiving: tell it this one is gone
    shutdown(ptr);
    if (p.alive.fetchSub(1, .acq_rel) != 1) return;
    for (&p.pipes) |*pipe| pipe.freeRest(p.io, p.gpa);
    p.gpa.destroy(p);
}

test "frames go both ways and end when finished" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const ends = try pair(gpa, io);
    defer for (ends) |e| e.destroy();

    try ends[0].send(&.{try gpa.dupe(u8, "hello")});
    try ends[1].send(&.{ try gpa.dupe(u8, "a"), try gpa.dupe(u8, "b") });

    const hello = (try ends[1].receive()).?;
    defer gpa.free(hello);
    try std.testing.expectEqualStrings("hello", hello);

    const a = (try ends[0].receive()).?;
    defer gpa.free(a);
    try std.testing.expectEqualStrings("a", a);

    ends[1].finish();
    const b = (try ends[0].receive()).?;
    defer gpa.free(b);
    try std.testing.expectEqualStrings("b", b);
    try std.testing.expectEqual(null, try ends[0].receive());

    try std.testing.expectError(error.ConnectionLost, ends[1].send(&.{try gpa.dupe(u8, "late")}));
}

test "frames left in flight are freed" {
    const gpa = std.testing.allocator;
    const ends = try pair(gpa, std.testing.io);
    try ends[0].send(&.{try gpa.dupe(u8, "never read")});
    ends[0].destroy();
    ends[1].destroy();
}
