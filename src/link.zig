//! One connection's tasks: a reader that passes incoming frames to the owner's inbox,
//! and a writer that sends what the owner queues. The owner (a server or a client)
//! only ever touches its own state from its tick, through `poll`; these tasks never
//! touch it, they only use the queues.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Connection = @import("transport.zig").Connection;

const log = std.log.scoped(.client_server);

/// Why a connection's reader stopped.
pub const End = enum {
    /// the peer finished sending
    closed,
    connection_lost,
    frame_too_long,
    out_of_memory,
};

/// Something for the owner's tick to handle.
pub const Item = struct {
    /// which connection, for a server; `generation` tells an old connection's late
    /// items from the one that took its slot
    slot: u16,
    generation: u16,
    what: union(enum) {
        frame: []u8,
        ended: End,
        /// a new connection for a server, from its listener or a loopback
        connection: Connection,
    },

    pub fn deinit(item: Item, gpa: Allocator) void {
        switch (item.what) {
            .frame => |f| gpa.free(f),
            .ended => {},
            .connection => |c| c.destroy(),
        }
    }
};

pub const Inbox = Io.Queue(Item);

/// Frames the writer sends in one go, flushing once.
const write_batch = 64;

pub const Link = struct {
    gpa: Allocator,
    io: Io,
    transport: Connection,
    outbound: Io.Queue([]u8),
    outbound_buffer: [][]u8,
    reader: Io.Future(void),
    writer: Io.Future(void),

    /// Starts the tasks of a connection, which it takes over. `self` must not move
    /// until `stop`.
    pub fn start(
        self: *Link,
        gpa: Allocator,
        io: Io,
        connection: Connection,
        inbox: *Inbox,
        slot: u16,
        generation: u16,
        outbound_frames: u32,
    ) !void {
        const buffer = try gpa.alloc([]u8, outbound_frames);
        errdefer gpa.free(buffer);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .transport = connection,
            .outbound = .init(buffer),
            .outbound_buffer = buffer,
            .reader = undefined,
            .writer = undefined,
        };
        self.reader = try io.concurrent(readLoop, .{ self, inbox, slot, generation });
        errdefer _ = self.reader.cancel(io);
        self.writer = try io.concurrent(writeLoop, .{self});
    }

    /// Queues a frame to send, without waiting. False when the queue is full or the
    /// link is finishing; the frame is freed either way.
    pub fn queue(self: *Link, f: []u8) bool {
        const n = self.outbound.putUncancelable(self.io, &.{f}, 0) catch 0;
        if (n == 0) self.gpa.free(f);
        return n == 1;
    }

    /// Sends what is queued, then lets the peer know nothing more is coming.
    pub fn finish(self: *Link) void {
        self.outbound.close(self.io);
    }

    /// Stops the tasks, frees what is left and closes the connection.
    pub fn stop(self: *Link) void {
        const io = self.io;
        // shutting the connection down wakes the tasks if the transport can't be
        // canceled; canceling covers the inbox and the outbound queue
        self.transport.shutdown();
        self.outbound.close(io);
        self.reader.cancel(io);
        self.writer.cancel(io);
        var rest: [write_batch][]u8 = undefined;
        while (true) {
            const n = self.outbound.getUncancelable(io, &rest, 0) catch break;
            if (n == 0) break;
            for (rest[0..n]) |f| self.gpa.free(f);
        }
        self.gpa.free(self.outbound_buffer);
        self.transport.destroy();
        self.* = undefined;
    }

    fn readLoop(self: *Link, inbox: *Inbox, slot: u16, generation: u16) void {
        const end: End = while (true) {
            const f = self.transport.receive() catch |err| switch (err) {
                error.Canceled => return,
                error.ConnectionLost => break .connection_lost,
                error.FrameTooLong => break .frame_too_long,
                error.OutOfMemory => break .out_of_memory,
            } orelse break .closed;
            const item: Item = .{ .slot = slot, .generation = generation, .what = .{ .frame = f } };
            inbox.putOne(self.io, item) catch {
                // canceled, or the owner is gone
                self.gpa.free(f);
                return;
            };
        };
        const item: Item = .{ .slot = slot, .generation = generation, .what = .{ .ended = end } };
        inbox.putOne(self.io, item) catch {};
    }

    fn writeLoop(self: *Link) void {
        var batch: [write_batch][]u8 = undefined;
        while (true) {
            const n = self.outbound.get(self.io, &batch, 1) catch |err| switch (err) {
                error.Canceled => return,
                error.Closed => {
                    // everything queued before `finish` has been sent
                    self.transport.finish();
                    return;
                },
            };
            self.transport.send(batch[0..n]) catch |err| switch (err) {
                error.Canceled => return,
                // the reader sees it too, and reports it
                error.ConnectionLost => return,
            };
        }
    }
};
