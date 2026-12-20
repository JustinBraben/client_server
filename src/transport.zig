//! Transports carry frames (whole messages as bytes) between two ends. The server and
//! client only see a `Connection`, so a new transport (UDP, WebSocket, ...) plugs in by
//! implementing its vtable.
//!
//! A connection's `receive` and `send` are each called from one task at a time, and
//! may run at the same time as each other. All frames are allocated with the
//! connection's allocator; `receive` hands them over and `send` takes them.

const std = @import("std");

pub const tcp = @import("transport/tcp.zig");
pub const loopback = @import("transport/loopback.zig");

pub const ReceiveError = error{
    Canceled,
    /// the connection broke (reset, network down, ...)
    ConnectionLost,
    /// the peer sent a frame over the limit
    FrameTooLong,
    OutOfMemory,
};

pub const SendError = error{
    Canceled,
    ConnectionLost,
};

pub const Connection = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Blocks for the next frame. Null when the peer has finished sending.
        receive: *const fn (ptr: *anyopaque) ReceiveError!?[]u8,
        /// Sends the frames in order and flushes them. Frees them, even on error.
        send: *const fn (ptr: *anyopaque, frames: []const []u8) SendError!void,
        /// No more frames will be sent: the peer's `receive` returns null once it has
        /// read the ones already sent.
        finish: *const fn (ptr: *anyopaque) void,
        /// Stops both directions, so that a blocked `receive` or `send` returns soon.
        shutdown: *const fn (ptr: *anyopaque) void,
        /// Frees the connection, once nothing uses it any more.
        destroy: *const fn (ptr: *anyopaque) void,
    };

    pub fn receive(c: Connection) ReceiveError!?[]u8 {
        return c.vtable.receive(c.ptr);
    }

    pub fn send(c: Connection, frames: []const []u8) SendError!void {
        return c.vtable.send(c.ptr, frames);
    }

    pub fn finish(c: Connection) void {
        c.vtable.finish(c.ptr);
    }

    pub fn shutdown(c: Connection) void {
        c.vtable.shutdown(c.ptr);
    }

    pub fn destroy(c: Connection) void {
        c.vtable.destroy(c.ptr);
    }
};

test {
    std.testing.refAllDecls(@This());
}
