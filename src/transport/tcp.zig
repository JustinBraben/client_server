//! Frames over a TCP stream, as `frame.zig` lays them out.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const Allocator = std.mem.Allocator;
const frame = @import("../frame.zig");
const transport = @import("../transport.zig");
const Connection = transport.Connection;

const log = std.log.scoped(.client_server);

const buffer_len = 16 * 1024;

pub const Tcp = struct {
    gpa: Allocator,
    io: Io,
    stream: net.Stream,
    max_frame_len: u32,
    reader: net.Stream.Reader,
    writer: net.Stream.Writer,
    read_buffer: [buffer_len]u8,
    write_buffer: [buffer_len]u8,

    /// Takes over `stream`, which the connection closes when destroyed.
    pub fn create(gpa: Allocator, io: Io, stream: net.Stream, max_frame_len: u32) Allocator.Error!Connection {
        const self = try gpa.create(Tcp);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .max_frame_len = max_frame_len,
            .reader = undefined,
            .writer = undefined,
            .read_buffer = undefined,
            .write_buffer = undefined,
        };
        self.reader = stream.reader(io, &self.read_buffer);
        self.writer = stream.writer(io, &self.write_buffer);
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Connection.VTable = .{
        .receive = receive,
        .send = send,
        .finish = finish,
        .shutdown = shutdown,
        .destroy = destroy,
    };

    fn receive(ptr: *anyopaque) transport.ReceiveError!?[]u8 {
        const self: *Tcp = @ptrCast(@alignCast(ptr));
        return frame.read(&self.reader.interface, self.gpa, self.max_frame_len) catch |err| switch (err) {
            error.FrameTooLong => error.FrameTooLong,
            error.OutOfMemory => error.OutOfMemory,
            // the peer closed in the middle of a frame
            error.EndOfStream => error.ConnectionLost,
            error.ReadFailed => {
                const cause = self.reader.err orelse return error.ConnectionLost;
                if (cause == error.Canceled) return error.Canceled;
                return error.ConnectionLost;
            },
        };
    }

    fn send(ptr: *anyopaque, frames: []const []u8) transport.SendError!void {
        const self: *Tcp = @ptrCast(@alignCast(ptr));
        defer for (frames) |f| self.gpa.free(f);
        const w = &self.writer.interface;
        for (frames) |f| frame.write(w, f) catch return self.writeError();
        w.flush() catch return self.writeError();
    }

    fn writeError(self: *Tcp) transport.SendError {
        if (self.writer.err) |cause| if (cause == error.Canceled) return error.Canceled;
        return error.ConnectionLost;
    }

    fn finish(ptr: *anyopaque) void {
        const self: *Tcp = @ptrCast(@alignCast(ptr));
        self.stream.shutdown(self.io, .send) catch {};
    }

    fn shutdown(ptr: *anyopaque) void {
        const self: *Tcp = @ptrCast(@alignCast(ptr));
        self.stream.shutdown(self.io, .both) catch {};
    }

    fn destroy(ptr: *anyopaque) void {
        const self: *Tcp = @ptrCast(@alignCast(ptr));
        self.stream.close(self.io);
        self.gpa.destroy(self);
    }
};

/// Connects to a server.
pub fn connect(gpa: Allocator, io: Io, address: net.IpAddress, max_frame_len: u32) !Connection {
    const stream = try address.connect(io, .{ .mode = .stream });
    errdefer stream.close(io);
    return Tcp.create(gpa, io, stream, max_frame_len);
}

/// A listening socket, whose accepted streams become connections.
pub const Listener = struct {
    server: net.Server,

    pub fn listen(io: Io, address: net.IpAddress) !Listener {
        return .{ .server = try address.listen(io, .{ .reuse_address = true }) };
    }

    /// The address it listens on, with the port the system picked if it was 0.
    pub fn localAddress(self: *const Listener) net.IpAddress {
        return self.server.socket.address;
    }

    /// Blocks for the next connection.
    pub fn accept(self: *Listener, gpa: Allocator, io: Io, max_frame_len: u32) !Connection {
        const stream = try self.server.accept(io);
        errdefer stream.close(io);
        return Tcp.create(gpa, io, stream, max_frame_len);
    }

    pub fn deinit(self: *Listener, io: Io) void {
        self.server.deinit(io);
    }
};
