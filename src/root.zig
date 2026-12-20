//! client_server: networking for games with an authoritative server.
//!
//! A game describes its messages once with `Protocol`, and gets a `Server` (many
//! clients, over TCP and in-process loopback at once) and a `Client`. Both are driven
//! from the game's tick with `poll`; their network I/O runs in tasks of their own.
//! See README.md for an overview and `examples/` for whole programs.

const std = @import("std");

pub const codec = @import("codec.zig");
pub const frame = @import("frame.zig");
pub const transport = @import("transport.zig");
pub const Connection = transport.Connection;

const protocol = @import("protocol.zig");
pub const Protocol = protocol.Protocol;
pub const Spec = protocol.Spec;
pub const Config = protocol.Config;
pub const ClientId = protocol.ClientId;
pub const DisconnectReason = protocol.DisconnectReason;

test {
    std.testing.refAllDecls(@This());
    _ = protocol;
}
