//! client_server: networking for games with an authoritative server, over UDP.
//!
//! A game describes its messages once with `Protocol`, and gets a `Server` (many
//! clients, over UDP and in-process loopback at once) and a `Client`. Both are driven
//! from the game's tick: `poll` for what arrived, `send` with a `Delivery` for each
//! message, `flush` to put it on the wire. See README.md for an overview and
//! `examples/` for whole programs.

const std = @import("std");

pub const codec = @import("codec.zig");
pub const packet = @import("packet.zig");
pub const sim = @import("sim.zig");

const protocol = @import("protocol.zig");
pub const Protocol = protocol.Protocol;
pub const Spec = protocol.Spec;
pub const Config = protocol.Config;
pub const Delivery = protocol.Delivery;
pub const Stats = protocol.Stats;
pub const ClientId = protocol.ClientId;
pub const DisconnectReason = protocol.DisconnectReason;
pub const Conditions = sim.Conditions;

test {
    std.testing.refAllDecls(@This());
    _ = protocol;
    _ = @import("reliability.zig");
    _ = @import("socket.zig");

    // instantiate a protocol, so its code is checked
    const P = Protocol(.{
        .id = "TEST".*,
        .version = 1,
        .Join = []const u8,
        .ClientMsg = union(enum) { a: u32, b: []const u8 },
        .ServerMsg = union(enum) { c: u8 },
    });
    std.testing.refAllDecls(P.Server);
    std.testing.refAllDecls(P.Client);
}
