//! The chat example's messages, shared by its server and client.

const cs = @import("client_server");

pub const default_port: u16 = 7777;
pub const default_host = "127.0.0.1";

pub const Join = struct {
    name: []const u8,
};

pub const ClientMsg = union(enum) {
    /// a line typed by the player: a message, or a command starting with '/'
    say: []const u8,
};

pub const ServerMsg = union(enum) {
    said: struct { who: []const u8, text: []const u8 },
    joined: []const u8,
    left: struct { who: []const u8, why: []const u8 },
    /// an answer to a command, for the one who sent it
    info: []const u8,
};

pub const Net = cs.Protocol(.{
    .id = "CHAT".*,
    .version = 1,
    .Join = Join,
    .ClientMsg = ClientMsg,
    .ServerMsg = ServerMsg,
});
