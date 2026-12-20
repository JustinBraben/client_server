# client_server

Networking for games with an authoritative server, in Zig. A game describes its messages once, and gets a server that holds many clients at once and a client that joins it. The game's single-player can also run the server in-process and play through a loopback client, as Minecraft does, so single-player and multiplayer share one code path.

It has no dependencies beyond Zig's standard library. You will need Zig `0.17.1`.

## Overview

```zig
const cs = @import("client_server");

const Net = cs.Protocol(.{
    .id = "MYGM".*,          // tells this game's traffic from anything else
    .version = 1,             // bump it when a message changes
    .Join = struct { name: []const u8 },
    .ClientMsg = union(enum) { say: []const u8, move: struct { x: f32, y: f32, z: f32 } },
    .ServerMsg = union(enum) { said: struct { who: []const u8, text: []const u8 } },
});
```

The server:

```zig
const server = try Net.Server.create(gpa, io, .{ .max_clients = 16 });
defer server.destroy(); // tells the clients it's stopping
try server.listenTcp(try .parseIp4("0.0.0.0", 7777));

// every tick:
for (try server.poll(tick_arena)) |ev| switch (ev.kind) {
    .join_request => |join| server.accept(ev.client), // or server.reject(ev.client, "why")
    .message => |msg| switch (msg) { ... },
    .disconnected => |reason| ...,
};
try server.send(client_id, .{ .said = ... });
try server.broadcast(.{ .said = ... });
server.kick(client_id, "why");
```

The client:

```zig
const client = try Net.Client.connectTcp(gpa, io, address, .{ .name = "steve" }, .{});
// or, for single-player: try Net.Client.connectLoopback(gpa, io, server, join, .{})
defer client.destroy(); // leaves, if still connected

// every tick:
for (try client.poll(tick_arena)) |ev| switch (ev) {
    .connected => |my_id| ...,
    .message => |msg| ...,
    .disconnected => |reason| ...,
};
try client.send(.{ .say = "hello" });
```

Nothing here blocks the game's tick. Each connection has a reader task and a writer task of its own, so a slow or stalled client can't hold up the others. Messages are decoded during `poll` into the arena you pass it: keep the arena until you're done with that tick's events, then reset it.

### What the library handles

- **Encoding**: `src/codec.zig` turns plain Zig values into bytes and back: ints, floats, bools, enums, arrays, slices, optionals, structs and tagged unions. A type can do its own encoding with `netEncode` / `netDecode`, for compact chunk data say. Decoding checks everything, so a bad or hostile peer gets a protocol error and a disconnect, never a crash.
- **The handshake**: the client's hello carries the protocol id, version and `Join`. A wrong version is turned away with a message that says which versions differ. A full server says so. The game decides about everyone else.
- **Keepalive**: both sides ping every `keepalive_ms`, `roundTrip` gives the latest round trip time, and a peer that's silent for `timeout_ms` is dropped.
- **Disconnects**: every disconnect carries a reason (`left`, `kicked`, `rejected`, `server_full`, `version_mismatch`, `timed_out`, `too_slow`, `protocol_error`, `connection_lost`, `server_shutdown`...) and a message, sent before the connection closes.
- **Client ids**: `ClientId` is a slot index plus a generation, so an id from a client that left never names the next one in its slot.
- **Limits**: `Config` sets the maximum number of clients, the largest frame, and the queue sizes. A client whose outgoing queue fills up is dropped as `too_slow` instead of growing memory forever.

### Transports

A `Connection` (`src/transport.zig`) is anything that moves whole frames: `transport/tcp.zig` frames a TCP stream as `u32` length + payload, and `transport/loopback.zig` passes frames in memory. A server can listen on TCP and take loopback clients at the same time. To add a transport (UDP, WebSockets...), implement the `Connection` vtable, then pass each connection to `Client.connect` on the client and `Server.addConnection` on the server.

### Wire format

Each frame is one `ToServer` or `ToClient` value, encoded by `codec.zig`: a `u8` tag, 0 for the library's control messages (`hello`, `accepted`, `ping`, `pong`, `disconnect`) and 1 for the game's message, followed by the message. Integers are little endian, slices are a `u32` count then the elements, and unions are their tag then the active field. A hello starts with the tags, the 4-byte id and the `u32` version, so a server can check them before decoding the rest.

## Using it in a game

In the game's `build.zig.zon`, add it as a dependency (`zig fetch --save git+https://github.com/JustinBraben/client_server#<commit>`, optionally with `.lazy = true`), then in `build.zig`:

```zig
const cs = b.dependency("client_server", .{});
exe.root_module.addImport("client_server", cs.module("client_server"));
```

While working on both at once, `zig build --fork=<path to your client_server checkout>` builds the game against the local checkout without changing the `.zon`.

## Examples

```
zig build run-echo          # an echo server and client over TCP, in one process
zig build run-integrated    # single-player: a server and a loopback client in one process
zig build run-server        # a chat server on port 7777 (args: [port])
zig build run-client        # a chat client (args: [name] [host] [port])
```

For the chat, start the server in one terminal and a client in each of two or more others, e.g. `zig build run-client -- alice`. The first player to join can `/kick` others, everyone can `/list`, and `/quit` leaves.

## Tests

`zig build test` runs the codec and framing unit tests and the integration tests in `tests/`, which run servers and clients over loopback and TCP. They cover joins, rejections, a full server, version mismatches, kicks, broadcasts, timeouts, malformed input and shutdown.
